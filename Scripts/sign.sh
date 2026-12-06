#!/usr/bin/env bash
#
# Sign a MediaStackServer.app bundle inside-out with a Developer ID.
#
# The bundle contains three kinds of native payload that must each carry a
# hardened-runtime signature:
#   * .NET apphosts (Jellyfin, Sonarr, Radarr, Prowlarr) and the CoreCLR;
#   * Node.js and CPython, used by Seerr, Bazarr and the solver;
#   * Chromium and its helper apps, used by the solver.
#
# Signing the outer app alone is not enough: every nested executable is a
# separate process and needs the JIT entitlements itself. Files are signed
# deepest-first, then nested .app/.framework bundles, then the app.
#
# Usage:
#   Scripts/sign.sh <path/to/MediaStackServer.app>
#
# Environment:
#   MS_SIGN_IDENTITY       "Developer ID Application: ..." (default: first found)
#   MS_ENTITLEMENTS        app entitlements (default: Packaging/MediaStackServer.entitlements)
#   MS_NESTED_ENTITLEMENTS nested entitlements (default: Packaging/Nested.entitlements)
#   MS_SIGN_TIMESTAMP=none disable the secure timestamp (offline/local builds)
#   MS_SIGN_ADHOC=1        fall back to an ad-hoc signature when no identity exists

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

# 1. Every Mach-O payload, deepest first.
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

# 2. Nested application and framework bundles, deepest first.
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

# 3. The app itself. This seals the bundle and signs the main executable with
#    the app entitlements.
/usr/bin/codesign --force "$timestamp_arg" --options runtime \
    --entitlements "$app_entitlements" \
    --sign "$identity" "$app"

/usr/bin/codesign --verify --deep --strict --verbose=2 "$app" 2>&1 \
    | /usr/bin/tail -n 2 >&2 || ms_die "codesign verification failed"

ms_step "signed $macho_count Mach-O file(s) and $bundle_count nested bundle(s)"
ms_log "signing passed"
