#!/usr/bin/env bash
# Общие помощники конвейера вендоринга.
#
# Подключайте этот файл из скрипта, не запускайте напрямую:
#   source "$(dirname "$0")/lib/common.sh"
#
# Переменные окружения:
#   MS_VENDOR_DIR     корень стейджинга (по умолчанию: <репо>/Vendor)
#   MS_DOWNLOADS_DIR  кэш архивов (по умолчанию: <vendor>/downloads)
#   MS_FORCE=1        заново скачать и распаковать, даже если цель существует
#   MS_SKIP_SMOKE=1   пропустить smoke-тесты исполнимых файлов (в CI только
#                     перекрёстная проверка)

if [[ -n "${MS_COMMON_SH_LOADED:-}" ]]; then
    return 0
fi
MS_COMMON_SH_LOADED=1

set -euo pipefail

MS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MS_SCRIPTS_DIR="$(cd "$MS_LIB_DIR/.." && pwd)"
MS_ROOT="$(cd "$MS_SCRIPTS_DIR/.." && pwd)"
MS_VENDOR_DIR="${MS_VENDOR_DIR:-$MS_ROOT/Vendor}"
MS_DOWNLOADS_DIR="${MS_DOWNLOADS_DIR:-$MS_VENDOR_DIR/downloads}"
MS_COMPONENTS_DIR="$MS_VENDOR_DIR/components"
MS_TOOLS_DIR="$MS_VENDOR_DIR/tools"
MS_RUNTIMES_DIR="$MS_VENDOR_DIR/runtimes"
MS_LOCK_FILE="${MS_LOCK_FILE:-$MS_ROOT/Resources/components.lock.json}"
MS_UPDATE_LOCK="$MS_SCRIPTS_DIR/lib/update-lock.py"

export MS_ROOT MS_VENDOR_DIR MS_DOWNLOADS_DIR MS_COMPONENTS_DIR MS_TOOLS_DIR \
    MS_RUNTIMES_DIR MS_LOCK_FILE

if [[ -t 2 ]]; then
    MS_RED=$'\033[31m'
    MS_GREEN=$'\033[32m'
    MS_YELLOW=$'\033[33m'
    MS_BLUE=$'\033[34m'
    MS_RESET=$'\033[0m'
else
    MS_RED=""
    MS_GREEN=""
    MS_YELLOW=""
    MS_BLUE=""
    MS_RESET=""
fi

ms_log() {
    printf '%s==>%s %s\n' "$MS_BLUE" "$MS_RESET" "$*" >&2
}

ms_step() {
    printf '%s  -%s %s\n' "$MS_GREEN" "$MS_RESET" "$*" >&2
}

ms_warn() {
    printf '%swarning:%s %s\n' "$MS_YELLOW" "$MS_RESET" "$*" >&2
}

ms_die() {
    printf '%serror:%s %s\n' "$MS_RED" "$MS_RESET" "$*" >&2
    exit 1
}

ms_require_cmd() {
    local cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || ms_die "required command not found: $cmd"
    done
}

ms_sha256() {
    [[ -f "$1" ]] || ms_die "cannot hash missing file: $1"
    /usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{print $1}'
}

# Печатает зафиксированный sha256 артефакта компонента, URL которого содержит
# заданную подстроку. Ничего не печатает, если артефакт ещё не зафиксирован.
ms_lock_artifact_sha() {
    local id="$1" url_part="${2:-}"
    /usr/bin/python3 "$MS_UPDATE_LOCK" get-sha \
        --lock "$MS_LOCK_FILE" --id "$id" --url-contains "$url_part" 2>/dev/null || true
}

# Скачивает URL в путь кэша. Если `expected` непуст — архив проверяется до
# перемещения на место; несовпавший кэшированный файл перекачивается один раз,
# несовпавшая свежая загрузка — жёсткая ошибка.
ms_download() {
    local url="$1" dest="$2" expected="${3:-}"
    local part

    /bin/mkdir -p "$(dirname "$dest")"

    if [[ -f "$dest" ]]; then
        if [[ -z "$expected" ]]; then
            ms_step "cached $(basename "$dest")"
            return 0
        fi
        if [[ "$(ms_sha256 "$dest")" == "$expected" ]]; then
            ms_step "cached $(basename "$dest") (sha256 ok)"
            return 0
        fi
        ms_warn "sha256 mismatch in cached $(basename "$dest"), downloading again"
        /bin/rm -f "$dest"
    fi

    part="$dest.part.$$"
    ms_step "download $url"
    if ! /usr/bin/curl --fail --location --silent --show-error \
        --retry 3 --retry-delay 2 --connect-timeout 20 \
        --output "$part" "$url"; then
        /bin/rm -f "$part"
        ms_die "download failed: $url"
    fi

    if [[ -n "$expected" && "$(ms_sha256 "$part")" != "$expected" ]]; then
        /bin/rm -f "$part"
        ms_die "sha256 mismatch for $url (expected $expected)"
    fi

    /bin/mv "$part" "$dest"
}

# Распаковывает архив в пустой каталог.
ms_extract() {
    local archive="$1" dest="$2"
    /bin/rm -rf "$dest"
    /bin/mkdir -p "$dest"

    case "$archive" in
        *.tar.xz|*.txz)
            /usr/bin/tar -xJf "$archive" -C "$dest"
            ;;
        *.tar.gz|*.tgz)
            /usr/bin/tar -xzf "$archive" -C "$dest"
            ;;
        *.zip)
            /usr/bin/unzip -q "$archive" -d "$dest"
            ;;
        *)
            ms_die "unsupported archive format: $archive"
            ;;
    esac
}

# Архивы от апстрима обычно содержат один каталог верхнего уровня. Возвращает
# его либо корень распаковки, если содержимое лежит без обёртки.
ms_payload_root() {
    local dir="$1" entries count
    entries="$(/usr/bin/find "$dir" -mindepth 1 -maxdepth 1 -print)"
    if [[ -z "$entries" ]]; then
        ms_die "archive is empty: $dir"
    fi
    count="$(printf '%s\n' "$entries" | /usr/bin/wc -l | /usr/bin/tr -d ' ')"
    if [[ "$count" == "1" && -d "$entries" ]]; then
        printf '%s' "$entries"
    else
        printf '%s' "$dir"
    fi
}

# Заменяет `dest` распакованным содержимым.
ms_install_payload() {
    local src="$1" dest="$2"
    /bin/mkdir -p "$(dirname "$dest")"
    /bin/rm -rf "$dest"
    /bin/mv "$src" "$dest"
}

# Гарантирует, что бинарник только arm64. Толстые бинарники со срезом x86_64
# отклоняются: продукт по требованию только arm64.
ms_assert_arm64() {
    local path="$1" label="${2:-$1}" archs
    [[ -f "$path" ]] || ms_die "missing executable: $path"
    archs="$(/usr/bin/lipo -archs "$path" 2>/dev/null)" \
        || ms_die "$label is not a Mach-O executable"
    archs="$(printf '%s' "$archs" | /usr/bin/tr -d '[:space:]')"
    if [[ "$archs" != "arm64" ]]; then
        ms_die "$label must be arm64-only, got: $archs"
    fi
}

# Отклоняет бинарники, ссылающиеся на расположения Homebrew/MacPorts или
# несущие такие абсолютные rpath: они сломались бы на чистом Mac.
ms_assert_portable() {
    local path="$1" label="${2:-$1}" deps rpaths bad
    local pattern='(/opt/homebrew|/usr/local/(opt|Cellar)|/opt/local)'

    deps="$(/usr/bin/otool -L "$path" 2>/dev/null)" \
        || ms_die "otool failed for $label"

    bad="$(printf '%s\n' "$deps" | /usr/bin/grep -E "$pattern" || true)"
    if [[ -n "$bad" ]]; then
        ms_die "$label links against a non-portable path: $bad"
    fi

    rpaths="$(/usr/bin/otool -l "$path" 2>/dev/null \
        | /usr/bin/awk '/LC_RPATH/ { getline; getline; print }' || true)"
    bad="$(printf '%s\n' "$rpaths" | /usr/bin/grep -E "$pattern" || true)"
    if [[ -n "$bad" ]]; then
        ms_die "$label has a non-portable rpath: $bad"
    fi
}

# Apple Silicon отказываются исполнять неподписанный Mach-O код: ядро убивает
# его по SIGKILL. Тарболлы апстрима подписаны не всегда, поэтому каждый
# неподписанный Mach-O файл в стейдженном компоненте подписывается ad-hoc.
# Релизная упаковка переподписывает идентичностью Developer ID.
ms_adhoc_sign_tree() {
    local dir="$1" file count=0

    [[ "${MS_SKIP_SIGN:-0}" == "1" ]] && return 0

    while IFS= read -r file; do
        /usr/bin/file -b "$file" 2>/dev/null | /usr/bin/grep -q 'Mach-O' || continue
        if /usr/bin/codesign -v "$file" >/dev/null 2>&1; then
            continue
        fi
        /usr/bin/codesign --force --sign - --timestamp=none "$file" >/dev/null 2>&1 \
            || ms_die "ad-hoc signing failed: $file"
        count=$((count + 1))
    done < <(/usr/bin/find "$dir" -type f \
        \( -perm -u+x -o -name '*.so' -o -name '*.dylib' -o -name '*.node' \))

    if [[ "$count" -gt 0 ]]; then
        ms_step "ad-hoc signed $count Mach-O file(s) in $(basename "$dir")"
    fi
    return 0
}

# Останавливает фоновый smoke-процесс: SIGTERM, пауза, SIGKILL.
ms_stop_process() {
    local pid="$1" i
    /usr/bin/pkill -TERM -P "$pid" 2>/dev/null || true
    if kill -TERM "$pid" 2>/dev/null; then
        for i in 1 2 3 4 5 6 7 8 9 10; do
            kill -0 "$pid" 2>/dev/null || break
            /bin/sleep 1
        done
    fi
    /usr/bin/pkill -KILL -P "$pid" 2>/dev/null || true
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    return 0
}

# Запускает команду в минимальном окружении и ждёт, пока HTTP-эндпоинт
# ответит одним из ожидаемых кодов. Для серверов без флага версии
# (Bazarr, Seerr, решатель).
ms_smoke_http() {
    local port="$1" path="$2" limit="$3" expected="$4"
    shift 4
    [[ "${MS_SKIP_SMOKE:-0}" == "1" ]] && return 0

    local tmp pid i code
    tmp="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/mediastack-http.XXXXXX")"

    /usr/bin/env -i \
        PATH=/usr/bin:/bin:/usr/sbin:/sbin \
        HOME="$tmp" TMPDIR="$tmp" \
        "$@" >"$tmp/log" 2>&1 &
    pid=$!

    code=""
    i=0
    while [[ "$i" -lt "$limit" ]]; do
        if ! kill -0 "$pid" 2>/dev/null; then
            break
        fi
        code="$(/usr/bin/curl -s -o /dev/null -w '%{http_code}' --max-time 2 \
            "http://127.0.0.1:$port$path" || true)"
        case " $expected " in
            *" $code "*) break ;;
        esac
        /bin/sleep 1
        i=$((i + 1))
    done

    case " $expected " in
        *" $code "*) ;;
        *)
            ms_stop_process "$pid"
            ms_warn "smoke log:"
            /usr/bin/tail -n 40 "$tmp/log" >&2 || true
            /bin/rm -rf "$tmp"
            ms_die "no expected HTTP status ($expected) on 127.0.0.1:$port$path"
            ;;
    esac

    ms_step "HTTP $code on 127.0.0.1:$port$path"
    ms_stop_process "$pid"
    /bin/rm -rf "$tmp"
    return 0
}

# Выполняет команду в минимальном окружении с записываемыми HOME/TMPDIR и
# жёстким тайм-аутом. stdout/stderr пересылаются; возвращает статус команды
# (или 143 при тайм-ауте).
ms_run_clean() {
    local limit="$1"
    shift

    local tmp out err rc=0 pid watcher
    tmp="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/mediastack-smoke.XXXXXX")"
    out="$tmp/stdout"
    err="$tmp/stderr"

    /usr/bin/env -i \
        PATH=/usr/bin:/bin:/usr/sbin:/sbin \
        HOME="$tmp" TMPDIR="$tmp" \
        "$@" >"$out" 2>"$err" &
    pid=$!

    (
        /bin/sleep "$limit"
        kill -TERM "$pid" 2>/dev/null || true
        /bin/sleep 2
        kill -KILL "$pid" 2>/dev/null || true
    ) &
    watcher=$!

    wait "$pid" || rc=$?
    kill "$watcher" 2>/dev/null || true
    wait "$watcher" 2>/dev/null || true

    /bin/cat "$out"
    /bin/cat "$err" >&2
    /bin/rm -rf "$tmp"
    return "$rc"
}

# Smoke-тест произвольной команды в чистом окружении с проверкой, что вывод
# содержит `expected`.
ms_smoke_command() {
    local limit="$1" expected="$2"
    shift 2

    local out rc=0
    [[ "${MS_SKIP_SMOKE:-0}" == "1" ]] && return 0

    out="$(ms_run_clean "$limit" "$@" 2>&1)" || rc=$?
    if [[ "$rc" -ne 0 && "${MS_SMOKE_ALLOW_NONZERO:-0}" != "1" ]]; then
        ms_die "smoke test failed ($rc): $*"
    fi
    if [[ -n "$expected" && "$out" != *"$expected"* ]]; then
        ms_die "smoke test expected '$expected' from $*, got: $out"
    fi
    ms_step "$(/usr/bin/printf '%s' "$out" | /usr/bin/head -n 1)"
}

# Smoke-тест `<exe> --version`.
ms_smoke_version() {
    local exe="$1" expected="$2" limit="${3:-120}"
    [[ "${MS_SKIP_SMOKE:-0}" == "1" ]] && return 0
    ms_smoke_command "$limit" "$expected" "$exe" --version
}

# Фиксирует закреплённую версию и артефакт компонента в components.lock.json.
ms_lock_component() {
    local id="$1" version="$2" directory="$3" url="$4" sha256="$5" kind="${6:-archive}"
    /usr/bin/python3 "$MS_UPDATE_LOCK" set \
        --lock "$MS_LOCK_FILE" \
        --id "$id" \
        --version "$version" \
        --directory "$directory" \
        --artifact "$kind|$url|$sha256"
}

# Добавляет артефакт к существующему компоненту, не меняя его версию.
ms_lock_add_artifact() {
    local id="$1" url="$2" sha256="$3" kind="${4:-archive}"
    /usr/bin/python3 "$MS_UPDATE_LOCK" add-artifact \
        --lock "$MS_LOCK_FILE" \
        --id "$id" \
        --kind "$kind" \
        --url "$url" \
        --sha256 "$sha256"
}
