#!/usr/bin/env bash
#
# Подпись бандла MediaStackServer.app изнутри наружу с помощью Developer ID.
#
# Бандл содержит три вида нативного контента, каждый из которых должен иметь
# подпись hardened runtime:
#   * .NET-аппхосты (Jellyfin, Sonarr, Radarr, Prowlarr) и CoreCLR;
#   * Node.js и CPython, используемые Seerr, Bazarr и солвером;
#   * Chromium и его вспомогательные приложения, используемые солвером.
#
# Одной подписи внешнего приложения недостаточно: каждый вложенный
# исполняемый файл — отдельный процесс, и ему самому нужны JIT-entitlements.
# Файлы подписываются от самых глубоких к внешним, затем вложенные бандлы
# .app/.framework, затем само приложение.
#
# Использование:
#   Scripts/sign.sh <path/to/MediaStackServer.app>
#
# Переменные окружения:
#   MS_SIGN_IDENTITY       "Developer ID Application: ..." (по умолчанию: первый найденный)
#   MS_ENTITLEMENTS        entitlements приложения
#                           (по умолчанию: Packaging/MediaStackServer.entitlements)
#   MS_NESTED_ENTITLEMENTS вложенные entitlements (по умолчанию: Packaging/Nested.entitlements)
#   MS_SIGN_TIMESTAMP=none отключить secure timestamp (офлайн/локальные сборки)
#   MS_SIGN_ADHOC=1        при отсутствии идентификатора брать ad-hoc подпись

set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

ms_require_cmd codesign security

app="${1:-}"
[[ -n "$app" ]] || ms_die "usage: sign.sh <path/to/MediaStackServer.app>"
[[ -d "$app" ]] || ms_die "app bundle not found: $app"

app_entitlements="${MS_ENTITLEMENTS:-$MS_ROOT/Packaging/MediaStackServer.entitlements}"
nested_entitlements="${MS_NESTED_ENTITLEMENTS:-$MS_ROOT/Packaging/Nested.entitlements}"
[[ -f "$app_entitlements" ]] || ms_die "missing entitlements: $app_entitlements"
[[ -f "$nested_entitlements" ]] || ms_die "missing entitlements: $nested_entitlements"

identity="${MS_SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
    identity="$(/usr/bin/security find-identity -v -p codesigning 2>/dev/null \
        | /usr/bin/sed -n 's/.*"\(Developer ID Application:.*\)"/\1/p' \
        | /usr/bin/head -n 1 || true)"
fi

timestamp_arg="--timestamp"
if [[ "${MS_SIGN_TIMESTAMP:-}" == "none" ]]; then
    timestamp_arg="--timestamp=none"
fi

if [[ -z "$identity" ]]; then
    if [[ "${MS_SIGN_ADHOC:-0}" == "1" ]]; then
        identity="-"
        timestamp_arg="--timestamp=none"
        ms_warn "no Developer ID found; using an ad-hoc signature"
    else
        ms_die "no Developer ID Application identity found (set MS_SIGN_IDENTITY)"
    fi
fi

if [[ "$identity" == "-" ]]; then
    timestamp_arg="--timestamp=none"
fi

sign_one() {
    /usr/bin/codesign --force "$timestamp_arg" --options runtime \
        --entitlements "$nested_entitlements" \
        --sign "$identity" "$1"
}

ms_log "signing $(basename "$app") as $identity"

# 1. Каждый Mach-O контент, от самого глубокого.
macho_count=0
while IFS= read -r file; do
    /usr/bin/file -b "$file" 2>/dev/null | /usr/bin/grep -q 'Mach-O' || continue
    sign_one "$file"
    macho_count=$((macho_count + 1))
done < <(/usr/bin/find "$app/Contents" -type f \
    \( -perm -u+x -o -name '*.dylib' -o -name '*.so' -o -name '*.node' \) -print \
    | /usr/bin/awk -F/ '{ print NF "\t" $0 }' \
    | /usr/bin/sort -rn \
    | /usr/bin/cut -f2-)

# 2. Вложенные бандлы приложений и фреймворков, от самых глубоких.
bundle_count=0
while IFS= read -r bundle; do
    [[ "$bundle" == "$app" ]] && continue
    sign_one "$bundle"
    bundle_count=$((bundle_count + 1))
done < <(/usr/bin/find "$app/Contents" -type d \
    \( -name '*.app' -o -name '*.framework' -o -name '*.xpc' \) -print \
    | /usr/bin/awk -F/ '{ print NF "\t" $0 }' \
    | /usr/bin/sort -rn \
    | /usr/bin/cut -f2-)

# 3. Само приложение. Это запечатывает бандл и подписывает главный
#    исполняемый файл с entitlements приложения.
/usr/bin/codesign --force "$timestamp_arg" --options runtime \
    --entitlements "$app_entitlements" \
    --sign "$identity" "$app"

/usr/bin/codesign --verify --deep --strict --verbose=2 "$app" 2>&1 \
    | /usr/bin/tail -n 2 >&2 || ms_die "codesign verification failed"

ms_step "signed $macho_count Mach-O file(s) and $bundle_count nested bundle(s)"
ms_log "signing passed"
