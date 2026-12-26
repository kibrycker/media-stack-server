#!/usr/bin/env bash
#
# Сборка DMG с перетаскиванием в Applications из подписанного .app.
#
# Использование:
#   Scripts/make-dmg.sh <path/to/MediaStackServer.app> <output.dmg>
#
# DMG содержит приложение и симлинк на /Applications, поэтому Finder
# показывает привычную цель для перетаскивания. Для установки не нужны
# права администратора.

set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

ms_require_cmd hdiutil codesign

app="${1:-}"
output="${2:-}"
[[ -n "$app" && -n "$output" ]] || ms_die "usage: make-dmg.sh <app> <output.dmg>"
[[ -d "$app" ]] || ms_die "app bundle not found: $app"

version="$(/usr/bin/defaults read "$app/Contents/Info" CFBundleShortVersionString 2>/dev/null || echo 1.0)"
volume="MediaStack Server $version"

work="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/mediastack-dmg.XXXXXX")"
trap '/bin/rm -rf "$work"' EXIT

staging="$work/staging"
/bin/mkdir -p "$staging"
/usr/bin/ditto "$app" "$staging/$(basename "$app")"
/bin/ln -s /Applications "$staging/Applications"

/bin/mkdir -p "$(dirname "$output")"
/bin/rm -f "$output"

ms_log "creating $(basename "$output")"
# ULMO (LZFSE, максимальное сжатие): ~1.22 GiB против ~1.54 GiB у UDZO
# с дефолтным zlib; поддерживается на всех целевых версиях macOS (14+).
/usr/bin/hdiutil create \
    -volname "$volume" \
    -srcfolder "$staging" \
    -ov -format ULMO \
    "$output" >/dev/null

# Подписываем и образ диска, чтобы Gatekeeper мог оценить саму загрузку.
identity="${MS_SIGN_IDENTITY:-}"
if [[ "${MS_SKIP_SIGN:-0}" == "1" ]]; then
    identity=""
    ms_warn "MS_SKIP_SIGN=1: DMG left unsigned"
elif [[ -z "$identity" ]]; then
    identity="$(/usr/bin/security find-identity -v -p codesigning 2>/dev/null \
        | /usr/bin/sed -n 's/.*"\(Developer ID Application:.*\)"/\1/p' \
        | /usr/bin/head -n 1 || true)"
fi
if [[ -n "$identity" ]]; then
    timestamp_arg="--timestamp"
    [[ "${MS_SIGN_TIMESTAMP:-}" == "none" ]] && timestamp_arg="--timestamp=none"
    /usr/bin/codesign --force "$timestamp_arg" --sign "$identity" "$output"
    ms_step "signed $(basename "$output")"
else
    ms_warn "no Developer ID found; DMG left unsigned"
fi

ms_step "wrote $output ($(/usr/bin/du -h "$output" | /usr/bin/cut -f1))"
