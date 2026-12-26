#!/usr/bin/env bash
#
# Отправка подписанного .app или .dmg в службу нотаризации Apple и
# прикрепление (stapling) билета.
#
# Учётные данные, в порядке приоритета:
#   MS_NOTARY_PROFILE      профиль keychain, созданный через `notarytool store-credentials`
#   APPLE_ID + APPLE_TEAM_ID + APPLE_APP_PASSWORD
#
# Использование:
#   Scripts/notarize.sh <path/to/artifact>

set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

ms_require_cmd xcrun

target="${1:-}"
[[ -n "$target" ]] || ms_die "usage: notarize.sh <app-or-dmg>"
[[ -e "$target" ]] || ms_die "artifact not found: $target"

if [[ -n "${MS_NOTARY_PROFILE:-}" ]]; then
    submit=(--keychain-profile "$MS_NOTARY_PROFILE")
elif [[ -n "${APPLE_ID:-}" && -n "${APPLE_TEAM_ID:-}" && -n "${APPLE_APP_PASSWORD:-}" ]]; then
    submit=(
        --apple-id "$APPLE_ID"
        --team-id "$APPLE_TEAM_ID"
        --password "$APPLE_APP_PASSWORD"
    )
else
    ms_die "notarization credentials missing: set MS_NOTARY_PROFILE or APPLE_ID/APPLE_TEAM_ID/APPLE_APP_PASSWORD"
fi

work=""
cleanup() {
    if [[ -n "$work" ]]; then
        /bin/rm -rf "$work"
    fi
}
trap cleanup EXIT

submit_target="$target"
staple_target="$target"
if [[ -d "$target" ]]; then
    # notarytool принимает архивы, а не каталоги бандлов.
    work="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/mediastack-notary.XXXXXX")"
    submit_target="$work/$(basename "$target").zip"
    /usr/bin/ditto -c -k --keepParent "$target" "$submit_target"
fi

ms_log "submitting $(basename "$submit_target") to the notary service"
/usr/bin/xcrun notarytool submit "$submit_target" "${submit[@]}" --wait

ms_log "stapling $(basename "$staple_target")"
/usr/bin/xcrun stapler staple "$staple_target"
/usr/bin/xcrun stapler validate "$staple_target"

ms_log "notarization and stapling passed"
