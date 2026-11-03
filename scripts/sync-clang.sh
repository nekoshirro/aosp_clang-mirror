#!/usr/bin/env bash
set -euo pipefail

# AOSP Clang Mirror Synchronizer
# Checks upstream AOSP Gitiles for Clang toolchains (21+) and mirrors them to GitHub Releases.

UPSTREAM_REPO="https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86"
GITHUB_REPOSITORY="${GITHUB_REPOSITORY:-nekoshirro/aosp_clang-mirror}"
WORK_DIR="${RUNNER_TEMP:-/tmp}/aosp-sync-work"
MIN_CLANG_MAJOR="${MIN_CLANG_MAJOR:-21}"

log() {
    echo "[$(date -u +'%Y-%m-%dT%H:%M:%SZ')] $*"
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || {
        echo "Error: Required command '$1' is not installed." >&2
        exit 1
    }
}

require_cmd "curl"
require_cmd "jq"
require_cmd "git"
require_cmd "gh"
require_cmd "tar"

mkdir -p "$WORK_DIR"

# Collect unique upstream refs to inspect
get_upstream_refs() {
    local refs=()
    refs+=("refs/heads/main-kernel")
    refs+=("refs/heads/main")

    # Discover any active main-kernel-* branches
    local dynamic_kernel_heads
    dynamic_kernel_heads=$(git ls-remote --heads "$UPSTREAM_REPO" "refs/heads/main-kernel*" 2>/dev/null | awk '{print $2}')
    while IFS= read -r head_ref; do
        [[ -n "$head_ref" ]] && refs+=("$head_ref")
    done <<< "$dynamic_kernel_heads"

    # Discover recent Android platform release tags (e.g. android-16.*, android-17.*)
    local dynamic_tags
    dynamic_tags=$(git ls-remote --tags "$UPSTREAM_REPO" "refs/tags/android-[1-9][0-9]*" 2>/dev/null | awk '{print $2}' | grep -v '\^{}' | sort -V | tail -n 5)
    while IFS= read -r tag_ref; do
        [[ -n "$tag_ref" ]] && refs+=("$tag_ref")
    done <<< "$dynamic_tags"

    # Remove duplicates
    printf '%s\n' "${refs[@]}" | sort -u
}

log "Scanning upstream references from $UPSTREAM_REPO..."
UPSTREAM_REFS=$(get_upstream_refs)

# Associative map to track highest revision per Clang major version
declare -A DETECTED_VERSIONS=()
declare -A DETECTED_REFS=()
declare -A DETECTED_COMMITS=()

for ref in $UPSTREAM_REFS; do
    log "Checking ref: $ref"
    tree_json="$WORK_DIR/tree_$(echo "$ref" | tr '/' '_').json"
    
    # Query gitiles JSON tree
    if ! curl -sL --retry 3 --connect-timeout 15 "${UPSTREAM_REPO}/+/${ref}/?format=JSON" > "$tree_json"; then
        log "Warning: Failed to query tree for $ref, skipping."
        continue
    fi
    
    # Gitiles JSON prepends magic line ")]}'\n"
    sed -i '1s/^[^{]*//' "$tree_json"
    
    # Find commit SHA for direct archiving
    commit_sha=$(jq -r '.commit // empty' "$tree_json" 2>/dev/null || true)
    if [[ -z "$commit_sha" ]]; then
        commit_sha=$(git ls-remote "$UPSTREAM_REPO" "$ref" 2>/dev/null | awk '{print $1}')
    fi

    # Extract clang directories matching pattern clang-r*
    clang_dirs=$(jq -r '.entries[].name // empty' "$tree_json" 2>/dev/null | grep -E '^clang-r[0-9]+[a-z]?$' || true)

    for cdir in $clang_dirs; do
        # Query AndroidVersion.txt
        version_raw=$(curl -sL --retry 3 --connect-timeout 10 "${UPSTREAM_REPO}/+/${ref}/${cdir}/AndroidVersion.txt?format=TEXT" 2>/dev/null | base64 -d 2>/dev/null | head -n1 | tr -d '\r\n' || true)
        
        if [[ -z "$version_raw" || ! "$version_raw" =~ ^[0-9]+ ]]; then
            continue
        fi

        major_ver="${version_raw%%.*}"
        if (( major_ver < MIN_CLANG_MAJOR )); then
            continue
        fi

        log "  Found toolchain: $cdir (version $version_raw, Clang $major_ver) in $ref"

        # Track directory, version, ref, commit
        key="${cdir}"
        DETECTED_VERSIONS["$key"]="$version_raw"
        DETECTED_REFS["$key"]="$ref"
        DETECTED_COMMITS["$key"]="${commit_sha:-$ref}"
    done
done

log "Inspection complete. Processing candidate toolchains..."

for cdir in "${!DETECTED_VERSIONS[@]}"; do
    full_ver="${DETECTED_VERSIONS[$cdir]}"
    major_ver="${full_ver%%.*}"
    source_ref="${DETECTED_REFS[$cdir]}"
    source_commit="${DETECTED_COMMITS[$cdir]}"
    target_tag="clang-${major_ver}"
    archive_name="${cdir}.tar.gz"
    archive_path="$WORK_DIR/$archive_name"

    log "Checking GitHub Release for $target_tag (asset: $archive_name)..."

    # Check if release exists
    release_info=$(gh release view "$target_tag" --repo "$GITHUB_REPOSITORY" --json id,name,assets 2>/dev/null || true)
    
    if [[ -n "$release_info" ]]; then
        # Check if asset already exists
        asset_exists=$(echo "$release_info" | jq -r --arg name "$archive_name" '.assets[]? | select(.name == $name) | .name')
        if [[ "$asset_exists" == "$archive_name" ]]; then
            log "Asset $archive_name already exists in release $target_tag. Skipping."
            continue
        fi
    fi

    log "New toolchain detected: $cdir ($full_ver) for release $target_tag. Starting mirror..."

    # Method 1: Try downloading direct prebuilt archive from Gitiles
    download_success=0
    direct_archive_url="${UPSTREAM_REPO}/+archive/${source_commit}/${cdir}.tar.gz"
    log "Attempting direct archive download: $direct_archive_url"
    if curl -fSL --retry 3 --connect-timeout 30 "$direct_archive_url" -o "$archive_path" 2>/dev/null; then
        if tar -tzf "$archive_path" >/dev/null 2>&1; then
            log "Direct archive download succeeded and verified."
            download_success=1
        else
            log "Direct archive corrupted, cleaning up..."
            rm -f "$archive_path"
        fi
    fi

    # Method 2: Fallback to Git blobless sparse-checkout if direct archive fails
    if (( download_success == 0 )); then
        log "Falling back to Git sparse-checkout..."
        sparse_repo_dir="$WORK_DIR/git_sparse_${cdir}"
        rm -rf "$sparse_repo_dir"
        
        git clone --filter=blob:none --no-checkout --depth 1 "$UPSTREAM_REPO" "$sparse_repo_dir"
        (
            cd "$sparse_repo_dir"
            git sparse-checkout set "$cdir"
            git checkout "$source_commit"
            tar -czf "$archive_path" -C "$cdir" .
        )
        rm -rf "$sparse_repo_dir"

        if tar -tzf "$archive_path" >/dev/null 2>&1; then
            log "Sparse-checkout package succeeded and verified."
            download_success=1
        else
            log "Error: Failed to package $cdir."
            rm -f "$archive_path"
            continue
        fi
    fi

    # Ensure GitHub Release exists
    if [[ -z "$release_info" ]]; then
        log "Creating release $target_tag..."
        release_notes=$(printf 'AOSP Clang %s prebuilt toolchain for linux-x86_64.\n\nUpstream details:\n- Version: %s\n- Revision: %s\n- Source Reference: %s\n- Upstream: %s/+/%s/%s' \
            "$major_ver" "$full_ver" "$cdir" "$source_ref" "$UPSTREAM_REPO" "$source_ref" "$cdir")

        gh release create "$target_tag" \
            --repo "$GITHUB_REPOSITORY" \
            --title "AOSP Clang ${major_ver} (${cdir#clang-})" \
            --notes "$release_notes"
    fi

    # Upload asset to release
    log "Uploading $archive_name to release $target_tag..."
    gh release upload "$target_tag" "$archive_path" --repo "$GITHUB_REPOSITORY" --clobber
    log "Successfully uploaded $archive_name to $target_tag."

    rm -f "$archive_path"
done

log "AOSP Clang mirror synchronization completed successfully."
