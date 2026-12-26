#!/usr/bin/env bash
#
# Релиз одной командой: сборка, стейджинг вендоренного содержимого, проверка,
# подпись, нотаризация и упаковка DMG «перетащи в Applications».
#
# Использование:
#   Scripts/release.sh
#
# Переменные окружения:
#   MS_VERSION=1.0.0            переопределяет MARKETING_VERSION
#   MS_BUILD_DIR=<каталог>      корень вывода (по умолчанию: build/release)
#   MS_SKIP_VENDOR_VERIFY=1     пропустить Scripts/verify-vendor.sh
#   MS_SKIP_SIGN=1              пропустить подпись (локальная smoke-сборка)
#   MS_SKIP_NOTARIZE=1          пропустить отправку в notarytool и проверки Gatekeeper
#   MS_SKIP_DMG=1               собрать и подписать только .app
#   MS_CLEAN=1                  удалить DerivedData перед сборкой
#   MS_NOTARY_PROFILE=...       профиль ключевой цепочки notarytool
#   APPLE_ID / APPLE_TEAM_ID / APPLE_APP_PASSWORD
#   MS_SIGN_IDENTITY=...        идентичность Developer ID Application
#   MS_APPCAST_URL=...          URL appcast Sparkle, запекаемый в Info.plist
#   MS_COMPONENTS_FEED_URL=...  URL подписанного манифеста обновлений компонентов
#   MS_UPDATE_PUBLIC_KEY=...    EdDSA-публичный ключ для appcast Sparkle

set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

ms_require_cmd xcodebuild ditto codesign hdiutil plutil

build_root="${MS_BUILD_DIR:-$MS_ROOT/build/release}"
derived="$build_root/DerivedData"
app="$build_root/MediaStackServer.app"
log="$build_root/release.log"
report="$build_root/acceptance.md"
checks="$build_root/checks.txt"

/bin/mkdir -p "$build_root"
: >"$log"
: >"$checks"
exec > >(/usr/bin/tee -a "$log") 2>&1

version="${MS_VERSION:-}"
started_at="$(/bin/date '+%Y-%m-%d %H:%M:%S %z')"
commit="$(/usr/bin/git -C "$MS_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
dmg=""
signing="skipped"
notarization="skipped"

record() {
    printf '%s\n' "$*" >>"$checks"
}

finalize() {
    local exit_code=$?
    if [[ "$exit_code" -ne 0 ]]; then
        record "- [ ] Сборка завершилась с ошибкой (код $exit_code). Подробности: \`$log\`."
    fi
    exit "$exit_code"
}
trap finalize EXIT

run_step() {
    local name="$1"
    shift
    ms_log "$name"
    "$@"
    record "- [x] $name"
}

# 1. NOTICE и аудит вендора.
run_step "NOTICE regenerated" "$MS_SCRIPTS_DIR/generate-notice.sh"
if [[ "${MS_SKIP_VENDOR_VERIFY:-0}" == "1" ]]; then
    record "- [ ] verify-vendor.sh skipped by MS_SKIP_VENDOR_VERIFY"
else
    run_step "Vendored components verified" "$MS_SCRIPTS_DIR/verify-vendor.sh"
fi

# 2. Релизная сборка.
if [[ "${MS_CLEAN:-0}" == "1" ]]; then
    /bin/rm -rf "$derived"
fi
run_step "Release build" \
    /usr/bin/xcodebuild \
    -project "$MS_ROOT/MediaStackServer.xcodeproj" \
    -scheme MediaStackServer \
    -configuration Release \
    -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$derived" \
    CODE_SIGNING_ALLOWED=NO \
    MS_APPCAST_URL="${MS_APPCAST_URL:-}" \
    MS_COMPONENTS_FEED_URL="${MS_COMPONENTS_FEED_URL:-}" \
    MS_UPDATE_PUBLIC_KEY="${MS_UPDATE_PUBLIC_KEY:-}" \
    build

built_app="$derived/Build/Products/Release/MediaStackServer.app"
[[ -d "$built_app" ]] || ms_die "release build did not produce $built_app"

if [[ -n "$version" ]]; then
    # По умолчанию берётся MARKETING_VERSION из проекта; MS_VERSION переопределяет.
    /usr/bin/plutil -replace CFBundleShortVersionString -string "$version" \
        "$built_app/Contents/Info.plist"
fi

/bin/rm -rf "$app"
/usr/bin/ditto "$built_app" "$app"

# 3. Стейджинг вендоренного содержимого рядом с ресурсами приложения.
stage_payload() {
    local resources="$app/Contents/Resources"
    /bin/mkdir -p "$resources/Components" "$resources/Runtimes" "$resources/Tools"

    while IFS=$'\t' read -r id directory; do
        [[ -z "$id" ]] && continue
        source_dir="$MS_COMPONENTS_DIR/$directory"
        [[ -d "$source_dir" ]] || ms_die "missing staged component: $source_dir"
        /usr/bin/ditto "$source_dir" "$resources/Components/$directory"
    done < <(/usr/bin/python3 - "$MS_LOCK_FILE" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    data = json.load(handle)
for component in data["components"]:
    print("\t".join([component["id"], component["directory"]]))
PY
)

    for runtime in node-22.23.5 python-3.12.16 python-3.14.10; do
        [[ -d "$MS_RUNTIMES_DIR/$runtime" ]] || ms_die "missing runtime: $runtime"
        /usr/bin/ditto "$MS_RUNTIMES_DIR/$runtime" "$resources/Runtimes/$runtime"
    done

    if [[ -d "$MS_TOOLS_DIR" ]]; then
        /usr/bin/ditto "$MS_TOOLS_DIR" "$resources/Tools"
    fi

    /usr/bin/ditto "$MS_ROOT/Resources/components.lock.json" \
        "$resources/components.lock.json"
    /usr/bin/ditto "$MS_ROOT/Resources/NOTICE" "$resources/NOTICE"
    /usr/bin/ditto "$MS_ROOT/Resources/MediaStackSupervisorShim" \
        "$resources/MediaStackSupervisorShim"
    /bin/chmod 755 "$resources/MediaStackSupervisorShim"

    # pnpm оставляет ссылки только для dev-пакетов, которые были вычищены.
    # Битые символические ссылки валят codesign --deep, поэтому удаляем их
    # до подписи.
    /usr/bin/find "$app" -type l ! -exec /bin/test -e {} \; -delete 2>/dev/null || true
    /usr/bin/find "$app" -name '.DS_Store' -delete 2>/dev/null || true
}
run_step "Vendored payload staged" stage_payload

if [[ -z "$version" ]]; then
    version="$(/usr/bin/defaults read "$app/Contents/Info" CFBundleShortVersionString)"
fi
build_number="$(/usr/bin/defaults read "$app/Contents/Info" CFBundleVersion 2>/dev/null || echo 1)"

# 4. Структурный аудит до подписи.
run_step "Bundle verified before signing" \
    "$MS_SCRIPTS_DIR/verify-bundle.sh" "$app" --unsigned

# 5. Подпись.
if [[ "${MS_SKIP_SIGN:-0}" == "1" ]]; then
    record "- [ ] Signing skipped by MS_SKIP_SIGN"
    signing="skipped"
else
    run_step "Nested code and app signed" "$MS_SCRIPTS_DIR/sign.sh" "$app"
    run_step "Signed bundle verified" "$MS_SCRIPTS_DIR/verify-bundle.sh" "$app"
    if [[ "${MS_SIGN_ADHOC:-0}" == "1" ]]; then
        signing="ad-hoc"
    else
        signing="Developer ID"
    fi
fi

# 6. Нотаризация приложения до упаковки.
if [[ "${MS_SKIP_NOTARIZE:-0}" == "1" ]]; then
    record "- [ ] Notarization skipped by MS_SKIP_NOTARIZE"
    notarization="skipped"
else
    run_step "App notarized and stapled" "$MS_SCRIPTS_DIR/notarize.sh" "$app"
    run_step "Gatekeeper accepted the app" \
        /usr/bin/spctl --assess --type execute --verbose=2 "$app"
    notarization="done"
fi

# 7. DMG.
if [[ "${MS_SKIP_DMG:-0}" == "1" ]]; then
    record "- [ ] DMG skipped by MS_SKIP_DMG"
else
    dmg="$build_root/MediaStackServer-$version.dmg"
    run_step "DMG created" "$MS_SCRIPTS_DIR/make-dmg.sh" "$app" "$dmg"

    if [[ "${MS_SKIP_NOTARIZE:-0}" != "1" ]]; then
        run_step "DMG notarized and stapled" "$MS_SCRIPTS_DIR/notarize.sh" "$dmg"
        run_step "Gatekeeper accepted the DMG" \
            /usr/bin/spctl --assess --type open --context context:primary-signature \
            --verbose=2 "$dmg"
    fi
fi

# 8. Отчёт приёмки.
{
    printf '# Отчёт приёмки MediaStack Server %s (%s)\n\n' "$version" "$build_number"
    printf -- '- Дата: %s\n' "$started_at"
    printf -- '- Коммит: `%s`\n' "$commit"
    printf -- '- Приложение: `%s`\n' "$app"
    if [[ -n "$dmg" ]]; then
        printf -- '- DMG: `%s` (%s)\n' "$dmg" \
            "$(/usr/bin/du -h "$dmg" | /usr/bin/cut -f1)"
    fi
    printf -- '- Подпись: %s\n' "$signing"
    printf -- '- Нотаризация: %s\n' "$notarization"
    printf -- '- Sparkle: %s\n' "${MS_APPCAST_URL:-не настроен}"
    printf -- '- Подробный лог: `%s`\n\n' "$log"
    printf '## Проверки\n\n'
    /bin/cat "$checks"
    printf '\n## Ручные шаги на чистой macOS\n\n'
    printf '1. Скопировать DMG на Mac без Homebrew, Docker, Python, Node.js и Java.\n'
    printf '2. Открыть DMG, перетащить приложение в Applications, запустить.\n'
    printf '3. Пройти онбординг и убедиться, что все восемь компонентов «работает».\n'
    printf '4. Добавить фильм через Seerr и проверить задачу в Radarr.\n'
    printf '5. Завершить приложение и проверить `ps`/порты на отсутствие сирот.\n'
} >"$report"

ms_log "release complete"
ms_log "app:  $app"
if [[ -n "$dmg" ]]; then
    ms_log "dmg:  $dmg"
fi
ms_log "report: $report"
