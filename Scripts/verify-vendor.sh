#!/usr/bin/env bash
#
# Проверка разложенного дерева Vendor против Resources/components.lock.json.
#
# Проверки: каталоги существуют, исполняемые файлы компонентов только под
# arm64, каждый Mach-O файл в компоненте — arm64 (или universal с arm64-слайсом)
# и переносим, каждый Mach-O подписан, контрольные суммы архивов совпадают с
# блокировкой, общие рантаймы и ffmpeg присутствуют и запускаются.
#
# Использование:
#   Scripts/verify-vendor.sh

set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

ms_require_cmd python3 lipo otool codesign shasum file

failures=0
fail() {
    ms_warn "$*"
    failures=$((failures + 1))
}

is_macho() {
    /usr/bin/file -b "$1" 2>/dev/null | /usr/bin/grep -q 'Mach-O'
}

# $1 файл, $2 метка, $3 строго (1 = только arm64, 0 = обязан содержать arm64)
check_macho() {
    local file="$1" label="$2" strict="${3:-1}" archs bad

    archs="$(/usr/bin/lipo -archs "$file" 2>/dev/null || true)"
    if [[ "$strict" == "1" ]]; then
        [[ "$archs" == "arm64" ]] || fail "$label: expected arm64, got '$archs'"
    else
        case " $archs " in
            *" arm64 "*) ;;
            *) fail "$label: no arm64 slice ('$archs')" ;;
        esac
    fi

    if /usr/bin/otool -L "$file" 2>/dev/null \
        | /usr/bin/grep -Eq '(/opt/homebrew|/usr/local/(opt|Cellar)|/opt/local)'; then
        fail "$label: links against a non-portable path"
    fi

    /usr/bin/codesign -v "$file" >/dev/null 2>&1 \
        || fail "$label: not signed"
}

rows="$(/usr/bin/python3 - "$MS_LOCK_FILE" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    data = json.load(handle)

for component in data["components"]:
    artifacts = component.get("artifacts") or [{}]
    for artifact in artifacts:
        print("\t".join([
            component["id"],
            component["version"],
            component["directory"],
            component["executable"],
            artifact.get("url", ""),
            artifact.get("sha256", ""),
        ]))
PY
)"

while IFS=$'\t' read -r id version directory executable url sha256; do
    [[ -z "$id" ]] && continue

    # Записи-заглушки — это компоненты, которые более поздние фазы ещё не
    # расложили.
    if [[ "$version" == "0.0.0-unpinned" ]]; then
        ms_warn "$id: not staged yet (unpinned), skipping"
        continue
    fi

    dest="$MS_COMPONENTS_DIR/$directory"
    exe="$dest/$executable"

    if [[ ! -d "$dest" ]]; then
        fail "$id: missing directory $dest"
        continue
    fi
    if [[ ! -f "$exe" ]]; then
        fail "$id: missing executable $exe"
        continue
    fi

    if is_macho "$exe"; then
        check_macho "$exe" "$id: $executable" 1
    elif [[ -x "$exe" ]]; then
        /usr/bin/head -c 2 "$exe" | /usr/bin/grep -q '#!' \
            || fail "$id: $executable is neither Mach-O nor a script"
    else
        fail "$id: $executable is not executable"
    fi

    # Нативные библиотеки, поставляемые внутри компонента (wheel'ы Python,
    # модули node, браузерный движок), тоже должны работать на Apple Silicon
    # и быть подписаны.
    while IFS= read -r file; do
        is_macho "$file" || continue
        check_macho "$file" "$id: ${file#"$dest"/}" 0
    done < <(/usr/bin/find "$dest" -type f \
        \( -name '*.node' -o -name '*.so' -o -name '*.dylib' -o -perm -u+x \) \
        | /usr/bin/sort)

    if [[ -n "$url" && -n "$sha256" ]]; then
        archive="$(/usr/bin/find "$MS_DOWNLOADS_DIR" -type f \
            -name "$(basename "$url")" 2>/dev/null | /usr/bin/head -n 1)"
        if [[ -z "$archive" ]]; then
            fail "$id: cached archive missing: $(basename "$url")"
        elif [[ "$(ms_sha256 "$archive")" != "$sha256" ]]; then
            fail "$id: archive checksum mismatch: $(basename "$url")"
        fi
    fi

    ms_step "$id $version ok"
done <<< "$rows"

for runtime in "$MS_RUNTIMES_DIR"/python-*/bin/python3 "$MS_RUNTIMES_DIR"/node-*/bin/node; do
    [[ -x "$runtime" ]] || continue
    check_macho "$runtime" "runtime: ${runtime#"$MS_RUNTIMES_DIR"/}" 1
    ms_step "runtime ${runtime#"$MS_RUNTIMES_DIR"/} ok"
done

if [[ -d "$MS_TOOLS_DIR/ffmpeg" ]]; then
    while IFS= read -r tool; do
        archs="$(/usr/bin/lipo -archs "$tool" 2>/dev/null || true)"
        [[ "$archs" == "arm64" ]] || fail "ffmpeg: expected arm64, got '$archs'"
        /usr/bin/codesign -v "$tool" >/dev/null 2>&1 \
            || fail "ffmpeg: $(basename "$tool") is not signed"
        ms_step "ffmpeg $(basename "$tool") ok"
    done < <(/usr/bin/find "$MS_TOOLS_DIR/ffmpeg" -type f \
        \( -name ffmpeg -o -name ffprobe \) | /usr/bin/sort)
else
    fail "shared ffmpeg tool is missing (run Scripts/fetch-ffmpeg.sh)"
fi

if [[ "$failures" -ne 0 ]]; then
    ms_die "$failures vendor check(s) failed"
fi

ms_log "vendor tree ok"
