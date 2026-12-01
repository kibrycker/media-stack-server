#!/usr/bin/env bash
#
# Regenerate Resources/NOTICE from the component manifest.
#
# Usage:
#   Scripts/generate-notice.sh

set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

ms_require_cmd python3

/usr/bin/python3 "$MS_SCRIPTS_DIR/lib/generate-notice.py" \
    "$MS_LOCK_FILE" "$MS_ROOT/Resources/NOTICE"

ms_log "done"
