#!/usr/bin/env bash
# Shared helpers for the vendoring pipeline.
#
# Source this file from a script; do not execute it:
#   source "$(dirname "$0")/lib/common.sh"
#
# Environment:
#   MS_VENDOR_DIR     staging root (default: <repo>/Vendor)
#   MS_DOWNLOADS_DIR  archive cache (default: <vendor>/downloads)
#   MS_FORCE=1        re-download and re-extract even if the target exists
#   MS_SKIP_SMOKE=1   skip executable smoke tests (CI cross-checks only)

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

# Print the pinned sha256 for a component artifact whose URL contains the
# given substring. Prints nothing when the artifact is not pinned yet.
ms_lock_artifact_sha() {
    local id="$1" url_part="${2:-}"
    /usr/bin/python3 "$MS_UPDATE_LOCK" get-sha \
        --lock "$MS_LOCK_FILE" --id "$id" --url-contains "$url_part" 2>/dev/null || true
}

# Download a URL to a cache path. When `expected` is non-empty the archive is
# verified before it is moved into place; a mismatching cached file is refetched
# once, a mismatching fresh download is a hard error.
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

# Extract an archive into an empty directory.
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

# Archives from upstream usually contain one top-level directory. Return that
# directory, or the extraction root when the payload is flat.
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

# Replace `dest` with the extracted payload.
ms_install_payload() {
    local src="$1" dest="$2"
    /bin/mkdir -p "$(dirname "$dest")"
    /bin/rm -rf "$dest"
    /bin/mv "$src" "$dest"
}

# Ensure the binary is arm64-only. Fat binaries with an x86_64 slice are
# rejected: the product is arm64-only by requirement.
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

# Reject binaries that link against Homebrew/MacPorts locations or carry such
# absolute rpaths. They would break on a clean Mac.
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

# Apple Silicon refuses to execute unsigned Mach-O code: the kernel kills it
# with SIGKILL. Upstream tarballs are not always signed, so ad-hoc sign every
# unsigned Mach-O file in a staged component. Release packaging re-signs with
# the Developer ID identity.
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
        \( -perm -111 -o -name '*.so' -o -name '*.dylib' -o -name '*.node' \))

    if [[ "$count" -gt 0 ]]; then
        ms_step "ad-hoc signed $count Mach-O file(s) in $(basename "$dir")"
    fi
    return 0
}

# Stop a background smoke-test process: SIGTERM, grace period, SIGKILL.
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

# Start a command in a minimal environment and wait until an HTTP endpoint
# answers with one of the expected status codes. Used for servers that do not
# expose a version flag (Bazarr, Seerr, the solver).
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

# Run a command with a minimal environment, a writable HOME/TMPDIR and a hard
# timeout. stdout/stderr are forwarded; returns the command status (or 143 on
# timeout).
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

# Smoke-test an arbitrary command in a clean environment and assert that the
# output contains `expected`.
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

# Smoke-test `<exe> --version`.
ms_smoke_version() {
    local exe="$1" expected="$2" limit="${3:-120}"
    [[ "${MS_SKIP_SMOKE:-0}" == "1" ]] && return 0
    ms_smoke_command "$limit" "$expected" "$exe" --version
}

# Record a component's pinned version and artifact in components.lock.json.
ms_lock_component() {
    local id="$1" version="$2" directory="$3" url="$4" sha256="$5" kind="${6:-archive}"
    /usr/bin/python3 "$MS_UPDATE_LOCK" set \
        --lock "$MS_LOCK_FILE" \
        --id "$id" \
        --version "$version" \
        --directory "$directory" \
        --artifact "$kind|$url|$sha256"
}

# Add an artifact to an existing component without touching its version.
ms_lock_add_artifact() {
    local id="$1" url="$2" sha256="$3" kind="${4:-archive}"
    /usr/bin/python3 "$MS_UPDATE_LOCK" add-artifact \
        --lock "$MS_LOCK_FILE" \
        --id "$id" \
        --kind "$kind" \
        --url "$url" \
        --sha256 "$sha256"
}
