#!/usr/bin/env bash
#
# Stage relocatable CPython runtimes from python-build-standalone.
#
#   Bazarr  -> CPython 3.12 (widest wheel coverage)
#   Solver  -> CPython 3.14 (Byparr requires ==3.14.*)
#
# Runtimes are shared: Vendor/runtimes/python-<version>, copied by release
# packaging to Contents/Resources/Runtimes. Component wrappers resolve them
# relative to their own directory, so no absolute paths are baked in.
#
# Usage:
#   Scripts/fetch-python-runtime.sh [3.12|3.14|all]

set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

ms_require_cmd curl tar shasum awk python3 lipo otool codesign

RELEASE="20261124"
BASE_URL="https://github.com/astral-sh/python-build-standalone/releases/download/$RELEASE"

# version|component that pins the artifact in the lock file
RUNTIMES=(
    "3.12.16|bazarr"
    "3.14.10|solver"
)

requested=("$@")
is_requested() {
    local version="$1" candidate
    [[ ${#requested[@]} -eq 0 ]] && return 0
    for candidate in ${requested[@]+"${requested[@]}"}; do
        [[ "$candidate" == "all" ]] && return 0
        [[ "$version" == "$candidate" || "$version" == "$candidate".* ]] && return 0
    done
    return 1
}

for spec in "${RUNTIMES[@]}"; do
    IFS='|' read -r version owner <<< "$spec"
    is_requested "$version" || continue

    ms_log "CPython $version (for $owner)"

    name="cpython-${version}+${RELEASE}-aarch64-apple-darwin-install_only.tar.gz"
    url="$BASE_URL/$name"
    archive="$MS_DOWNLOADS_DIR/python/$name"
    dest="$MS_RUNTIMES_DIR/python-$version"

    pinned="$(ms_lock_artifact_sha "$owner" "$name")"
    ms_download "$url" "$archive" "$pinned"
    sha256="$(ms_sha256 "$archive")"

    if [[ -x "$dest/bin/python3" && "${MS_FORCE:-0}" != "1" ]]; then
        ms_step "already staged at ${dest#$MS_ROOT/}"
    else
        tmp="$MS_VENDOR_DIR/.tmp/python-$version.$$"
        ms_extract "$archive" "$tmp"
        payload="$(ms_payload_root "$tmp")"
        ms_install_payload "$payload" "$dest"
        /bin/rm -rf "$tmp"
        ms_step "staged ${dest#$MS_ROOT/}"
    fi

    ms_assert_arm64 "$dest/bin/python3" "python-$version/bin/python3"
    ms_assert_portable "$dest/bin/python3" "python-$version/bin/python3"
    ms_adhoc_sign_tree "$dest"

    ms_smoke_command 120 "$version" "$dest/bin/python3" -c \
        'import platform, sys; print(platform.python_version(), sys.executable)'

    ms_lock_add_artifact "$owner" "$url" "$sha256" runtime
done

ms_log "done"
