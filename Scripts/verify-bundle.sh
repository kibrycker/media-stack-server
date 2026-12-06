#!/usr/bin/env bash
#
# Verify the assembled .app against Resources/components.lock.json.
#
# Checks:
#   * Info.plist, main executable, NOTICE and the supervisor shim;
#   * every component directory and executable from the manifest;
#   * shared runtimes (CPython for Bazarr/solver, Node.js for Seerr);
#   * ffmpeg/ffprobe;
#   * every Mach-O file is arm64-only and does not link against Homebrew;
#   * every Mach-O file is signed (unless --unsigned) and the app passes
#     `codesign --verify --deep --strict`.
#
# Usage:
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

# Components from the manifest.
while IFS=$'\t' read -r id directory executable; do
    [[ -z "$id" ]] && continue
    component="$resources/Components/$directory"
    exe="$component/$executable"
    [[ -d "$component" ]] || fail "$id: missing directory Components/$directory"
    # The bundle is read-only at runtime. Runtime caches (for example the
    # solver's GeoIP database) must live under Application Support or Caches;
    # writing them here invalidates the code signature after the first launch.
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

# Shared runtimes used by the launchers inside the components.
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

# Shared tools. Jellyfin receives {ffmpeg}; Bazarr looks for Tools/ffmpeg/*/bin.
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

# Architecture, portability and signature audit for every executable payload.
macho_count=0
while IFS= read -r file; do
    if ! /usr/bin/file -b "$file" 2>/dev/null | /usr/bin/grep -q 'Mach-O'; then
        continue
    fi
    macho_count=$((macho_count + 1))

    archs="$(/usr/bin/lipo -archs "$file" 2>/dev/null || true)"
    # The app and component entry points are arm64-only (checked above).
    # Third-party libraries may be universal as long as they contain an arm64
    # slice; the product still cannot run on Intel because the main executable
    # and every apphost are arm64-only.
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
