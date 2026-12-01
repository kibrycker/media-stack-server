#!/usr/bin/env bash
#
# Stage every baseline artifact and refresh Resources/components.lock.json.
#
# Usage:
#   Scripts/vendor-all.sh
#
# Individual stages can be run on their own; see the scripts in this directory.
# The script is idempotent: a second run reuses cached downloads and staged
# trees and produces an identical lock file.

set -euo pipefail

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Prebuilt .NET services and the shared ffmpeg tool.
"$SCRIPTS_DIR/fetch-dotnet-components.sh"
"$SCRIPTS_DIR/fetch-ffmpeg.sh"

# Shared runtimes.
"$SCRIPTS_DIR/fetch-python-runtime.sh"
"$SCRIPTS_DIR/fetch-node-runtime.sh"

# Components built from source or assembled from wheels.
"$SCRIPTS_DIR/build-bazarr.sh"
"$SCRIPTS_DIR/build-solver.sh"
"$SCRIPTS_DIR/build-seerr.sh"
"$SCRIPTS_DIR/build-transmission.sh"

"$SCRIPTS_DIR/generate-notice.sh"
"$SCRIPTS_DIR/verify-vendor.sh"

printf '\nBaseline staged in %s\n' "${MS_VENDOR_DIR:-$(cd "$SCRIPTS_DIR/.." && pwd)/Vendor}"
