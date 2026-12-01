#!/usr/bin/env bash
#
# Stage the official jellyfin-ffmpeg portable build for macOS arm64.
#
# ffmpeg/ffprobe are shipped as a shared tool: Jellyfin gets the directory via
# `--ffmpeg`, Bazarr via its `ffprobe_path` setting. The build is static, so no
# dylibs are copied.
#
# Usage:
#   Scripts/fetch-ffmpeg.sh
#
# Environment:
#   MS_FORCE=1      re-extract even when the target directory exists
#   MS_SKIP_SMOKE=1 skip `-version` smoke tests

set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

ms_require_cmd curl tar shasum awk python3 lipo otool

VERSION="8.1.3-2"
URL="https://github.com/jellyfin/jellyfin-ffmpeg/releases/download/v${VERSION}/jellyfin-ffmpeg_${VERSION}_portable_macarm64-gpl.tar.xz"

ms_log "ffmpeg $VERSION"

archive="$MS_DOWNLOADS_DIR/ffmpeg/$(basename "$URL")"
dest="$MS_TOOLS_DIR/ffmpeg/$VERSION"

# The artifact is pinned on the jellyfin component (ffmpeg is not a catalog
# component of its own). Reuse that pin when present.
pinned="$(ms_lock_artifact_sha jellyfin "$(basename "$URL")")"

ms_download "$URL" "$archive" "$pinned"
sha256="$(ms_sha256 "$archive")"

if [[ -x "$dest/bin/ffmpeg" && -x "$dest/bin/ffprobe" && "${MS_FORCE:-0}" != "1" ]]; then
    ms_step "already staged at ${dest#$MS_ROOT/}"
else
    tmp="$MS_VENDOR_DIR/.tmp/ffmpeg.$$"
    ms_extract "$archive" "$tmp"

    src_ffmpeg="$(/usr/bin/find "$tmp" -type f -name ffmpeg | /usr/bin/head -n 1)"
    src_ffprobe="$(/usr/bin/find "$tmp" -type f -name ffprobe | /usr/bin/head -n 1)"
    [[ -n "$src_ffmpeg" && -n "$src_ffprobe" ]] \
        || ms_die "ffmpeg/ffprobe not found inside $(basename "$archive")"

    /bin/mkdir -p "$dest/bin"
    /bin/cp "$src_ffmpeg" "$dest/bin/ffmpeg"
    /bin/cp "$src_ffprobe" "$dest/bin/ffprobe"
    /bin/chmod 755 "$dest/bin/ffmpeg" "$dest/bin/ffprobe"
    /bin/rm -rf "$tmp"
    ms_step "staged ${dest#$MS_ROOT/}"
fi

for tool in ffmpeg ffprobe; do
    ms_assert_arm64 "$dest/bin/$tool" "ffmpeg/$tool"
    ms_assert_portable "$dest/bin/$tool" "ffmpeg/$tool"
    ms_smoke_command 120 "$tool version ${VERSION%-*}" "$dest/bin/$tool" -version
done

ms_lock_add_artifact jellyfin "$URL" "$sha256" archive
ms_lock_add_artifact bazarr "$URL" "$sha256" archive

ms_log "done"
