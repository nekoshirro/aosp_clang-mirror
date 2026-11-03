# AOSP Clang Mirror

This repository provides prebuilt mirror releases of Google AOSP Clang toolchains extracted from the official Android prebuilts repository.

## Overview

Upstream prebuilt source:
- Upstream: https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86
- Host Architecture: linux-x86_64
- Target: Android platform and kernel builds

## Included Toolchains

- Clang 21: clang-r563880c (version 21.0.0, tag android-16.0.0_r4)
- Clang 22: clang-r596125 (version 22.0.2, branch main-kernel)
- Clang 23: clang-r614150 (version 23.0.1, branch main-kernel)

## Usage

Tarball archives (.tar.gz) can be downloaded directly from GitHub Releases.

## Automated Updates

A GitHub Actions workflow (`.github/workflows/sync-clang.yml`) runs automatically 4 times a day (every 6 hours) and supports manual triggering via workflow_dispatch.

The workflow:
1. Scans upstream branches (main-kernel, main, and recent Android tags) for new Clang revisions (Clang 21, 22, 23, 24, and newer).
2. Verifies whether each toolchain already exists in GitHub Releases.
3. Automatically downloads, packages, creates releases, and uploads any newly released toolchain.

### Required Secrets

- GITHUB_TOKEN: Automatically provided by GitHub Actions with contents:write permission.
- GH_TOKEN (Optional): If you prefer using a Personal Access Token with repo scope, add it as a repository secret named GH_TOKEN.
