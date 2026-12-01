#!/usr/bin/env bash
#
# Stage a relocatable Node.js runtime (darwin arm64) for Seerr.
#
# The official tarball ships headers, npm and corepack. The app only needs
# `bin/node`, so everything else is pruned to keep the bundle small.
#
# Layout: Vendor/runtimes/node-22.23.5/bin/node
#
# Usage:
#   Scripts/fetch-node-runtime.sh

set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

ms_require_cmd curl tar shasum awk python3 lipo otool codesign

VERSION="22.23.5"
BASE_URL="https://nodejs.org/dist/v$VERSION"
NAME="node-v$VERSION-darwin-arm64.tar.gz"
URL="$BASE_URL/$NAME"

ms_log "Node.js $VERSION"

archive="$MS_DOWNLOADS_DIR/node/$NAME"
dest="$MS_RUNTIMES_DIR/node-$VERSION"

# nodejs.org publishes SHASUMS256.txt; use it when reachable, otherwise fall
# back to the TOFU pin in the lock file.
published="$(/usr/bin/curl -fsSL --max-time 60 "$BASE_URL/SHASUMS256.txt" 2>/dev/null \
    | /usr/bin/awk -v name="$NAME" '$2 == name { print $1; exit }' || true)"
pinned="${published:-$(ms_lock_artifact_sha seerr "$NAME")}"

ms_download "$URL" "$archive" "$pinned"
sha256="$(ms_sha256 "$archive")"

if [[ -x "$dest/bin/node" && "${MS_FORCE:-0}" != "1" ]]; then
    ms_step "already staged at ${dest#$MS_ROOT/}"
else
    tmp="$MS_VENDOR_DIR/.tmp/node-$VERSION.$$"
    ms_extract "$archive" "$tmp"
    payload="$(ms_payload_root "$tmp")"
    ms_install_payload "$payload" "$dest"
    /bin/rm -rf "$tmp"
    ms_step "staged ${dest#$MS_ROOT/}"
fi

# Build-time tools and headers are not needed at runtime.
/bin/rm -rf "$dest/include" "$dest/share/doc" "$dest/share/man" \
    "$dest/share/systemtap" "$dest/lib/node_modules/npm" \
    "$dest/lib/node_modules/corepack" "$dest/bin/npm" "$dest/bin/npx" \
    "$dest/bin/corepack" "$dest/CHANGELOG.md" "$dest/README.md"

ms_assert_arm64 "$dest/bin/node" "node/bin/node"
ms_assert_portable "$dest/bin/node" "node/bin/node"
ms_adhoc_sign_tree "$dest"

ms_smoke_command 60 "v$VERSION" "$dest/bin/node" -e 'console.log(process.version)'

ms_lock_add_artifact seerr "$URL" "$sha256" runtime

ms_log "done"
