#!/usr/bin/env bash
#
# Раскладка переносимого рантайма Node.js (darwin arm64) для Seerr.
#
# Официальный тарболл содержит заголовки, npm и corepack. Приложению нужен
# только `bin/node`, поэтому остальное обрезается, чтобы бандл был меньше.
#
# Структура: Vendor/runtimes/node-22.23.5/bin/node
#
# Использование:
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

# nodejs.org публикует SHASUMS256.txt; используем его, если он доступен,
# иначе берём TOFU-фиксацию из файла блокировки.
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

# Инструменты и заголовки времени сборки на рантайме не нужны.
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
