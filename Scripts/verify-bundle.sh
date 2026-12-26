#!/usr/bin/env bash
#
# Проверка собранного .app против Resources/components.lock.json.
#
# Проверки:
#   * Info.plist, главный исполняемый файл, NOTICE и шим супервизора;
#   * каждый каталог компонента и исполняемый файл из манифеста;
#   * общие рантаймы (CPython для Bazarr/солвера, Node.js для Seerr);
#   * ffmpeg/ffprobe;
#   * каждый Mach-O файл только под arm64 и не линкуется на Homebrew;
#   * каждый Mach-O файл подписан (если не --unsigned) и приложение проходит
#     `codesign --verify --deep --strict`.
#
# Использование:
#   Scripts/verify-bundle.sh <path/to/MediaStackServer.app> [--unsigned]

set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

ms_require_cmd python3 lipo otool file

app="${1:-}"
if [[ -z "$app" ]]; then
    ms_die "usage: verify-bundle.sh <path/to/MediaStackServer.app> [--unsigned]"
fi
shift || true

unsigned=0
for arg in "$@"; do
    case "$arg" in
        --unsigned) unsigned=1 ;;
        *) ms_die "unknown argument: $arg" ;;
    esac
done

[[ -d "$app" ]] || ms_die "app bundle not found: $app"

failures=0
fail() {
    ms_warn "$*"
    failures=$((failures + 1))
}

resources="$app/Contents/Resources"
main="$app/Contents/MacOS/MediaStackServer"

ms_log "verifying $(basename "$app")"

[[ -f "$app/Contents/Info.plist" ]] || fail "missing Info.plist"
[[ -x "$main" ]] || fail "missing main executable"
[[ -f "$resources/components.lock.json" ]] || fail "missing components.lock.json"
[[ -f "$resources/NOTICE" ]] || fail "missing NOTICE"
[[ -d "$app/Contents/Frameworks/Sparkle.framework" ]] || fail "missing Sparkle.framework"
[[ -x "$resources/MediaStackSupervisorShim" ]] || fail "missing supervisor shim"

if [[ -x "$main" ]]; then
    archs="$(/usr/bin/lipo -archs "$main" 2>/dev/null || true)"
    [[ "$archs" == "arm64" ]] || fail "main executable must be arm64-only, got '$archs'"
fi

# Компоненты из манифеста.
while IFS=$'\t' read -r id directory executable; do
    [[ -z "$id" ]] && continue
    component="$resources/Components/$directory"
    exe="$component/$executable"
    [[ -d "$component" ]] || fail "$id: missing directory Components/$directory"
    # Бандл на рантайме read-only. Кэши рантайма (например, база GeoIP
    # солвера) должны лежать в Application Support или Caches; запись сюда
    # инвалидует кодовую подпись после первого запуска.
    if [[ "$id" == "solver" && -d "$component/state" ]]; then
        fail "$id: runtime state directory is shipped inside the bundle"
    fi
    if [[ -x "$exe" ]]; then
        if /usr/bin/file -b "$exe" 2>/dev/null | /usr/bin/grep -q 'Mach-O'; then
            archs="$(/usr/bin/lipo -archs "$exe" 2>/dev/null || true)"
            [[ "$archs" == "arm64" ]] || fail "$id: executable must be arm64-only, got '$archs'"
        elif /usr/bin/head -c 2 "$exe" | /usr/bin/grep -q '#!'; then
            :
        else
            fail "$id: executable is neither Mach-O nor a script"
        fi
    else
        fail "$id: missing executable Components/$directory/$executable"
    fi
done < <(/usr/bin/python3 - "$MS_LOCK_FILE" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    data = json.load(handle)
for component in data["components"]:
    print("\t".join([
        component["id"],
        component["directory"],
        component["executable"],
    ]))
PY
)

# Общие рантаймы, используемые лаунчерами внутри компонентов.
for runtime in node-22.23.5 python-3.12.16 python-3.14.10; do
    base="$resources/Runtimes/$runtime"
    [[ -d "$base" ]] || fail "missing runtime $runtime"
done
for binary in \
    "$resources/Runtimes/node-22.23.5/bin/node" \
    "$resources/Runtimes/python-3.12.16/bin/python3" \
    "$resources/Runtimes/python-3.14.10/bin/python3"; do
    if [[ -x "$binary" ]]; then
        archs="$(/usr/bin/lipo -archs "$binary" 2>/dev/null || true)"
        [[ "$archs" == "arm64" ]] || fail "$binary: runtime must be arm64-only, got '$archs'"
    else
        fail "runtime binary is not executable: $binary"
    fi
done

# Общие инструменты. Jellyfin получает {ffmpeg}; Bazarr ищет в Tools/ffmpeg/*/bin.
ffmpeg_count=0
ffprobe_count=0
if [[ -d "$resources/Tools/ffmpeg" ]]; then
    while IFS= read -r file; do
        case "$(basename "$file")" in
            ffmpeg) ffmpeg_count=$((ffmpeg_count + 1)) ;;
            ffprobe) ffprobe_count=$((ffprobe_count + 1)) ;;
        esac
    done < <(/usr/bin/find "$resources/Tools/ffmpeg" -type f -perm -u+x -print)
fi
[[ "$ffmpeg_count" -gt 0 ]] || fail "missing bundled ffmpeg"
[[ "$ffprobe_count" -gt 0 ]] || fail "missing bundled ffprobe"

# Аудит архитектуры, переносимости и подписи для каждого исполняемого контента.
macho_count=0
while IFS= read -r file; do
    if ! /usr/bin/file -b "$file" 2>/dev/null | /usr/bin/grep -q 'Mach-O'; then
        continue
    fi
    macho_count=$((macho_count + 1))

    archs="$(/usr/bin/lipo -archs "$file" 2>/dev/null || true)"
    # Точки входа приложения и компонентов только под arm64 (проверено выше).
    # Сторонние библиотеки могут быть universal, если содержат arm64-слайс;
    # продукт всё равно не запустится на Intel, так как главный исполняемый
    # файл и все аппхосты только под arm64.
    case " $archs " in
        *" arm64 "*) ;;
        *) fail "$file: no arm64 slice ('$archs')" ;;
    esac

    if /usr/bin/otool -L "$file" 2>/dev/null \
        | /usr/bin/grep -Eq '(/opt/homebrew|/usr/local/(opt|Cellar)|/opt/local)'; then
        fail "$file: links against a non-portable path"
    fi

    if [[ "$unsigned" -eq 0 ]]; then
        /usr/bin/codesign -v "$file" >/dev/null 2>&1 \
            || fail "$file: not signed"
    fi
done < <(/usr/bin/find "$app" -type f \
    \( -perm -u+x -o -name '*.dylib' -o -name '*.so' -o -name '*.node' \) -print)

[[ "$macho_count" -gt 0 ]] || fail "no Mach-O payload found in the bundle"

broken_links="$(/usr/bin/find "$app" -type l ! -exec /bin/test -e {} \; -print 2>/dev/null | /usr/bin/wc -l | /usr/bin/tr -d ' ')"
if [[ "$broken_links" != "0" ]]; then
    fail "$broken_links broken symbolic link(s); codesign --deep would reject the bundle"
fi

if [[ "$unsigned" -eq 0 ]]; then
    if ! /usr/bin/codesign --verify --deep --strict "$app" >/dev/null 2>&1; then
        fail "codesign --verify --deep --strict failed"
    fi
fi

if [[ "$failures" -gt 0 ]]; then
    ms_die "bundle verification failed with $failures issue(s)"
fi

ms_step "components, runtimes, tools and $macho_count Mach-O file(s) verified"
ms_log "bundle verification passed"
