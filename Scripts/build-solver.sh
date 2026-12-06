#!/usr/bin/env bash
#
# Stage the Cloudflare solver: Byparr 3.1.1 on CPython 3.14 with the
# invisible_playwright engine (patched Firefox) pre-fetched into the component.
#
# Layout:
#   Vendor/components/solver/3.1.1/
#     app/      Byparr source (main.py, src/)
#     lib/      pip --target packages
#     engine/   sealed browser engine
#     solver    launcher (loopback-only defaults; cache under MEDIASTACK_CACHE_DIR)
#
# Usage:
#   Scripts/build-solver.sh

set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

ms_require_cmd curl tar shasum awk python3 lipo otool codesign

VERSION="3.1.1"
PYTHON_VERSION="3.14.10"
URL="https://github.com/ThePhaseless/Byparr/archive/refs/tags/v${VERSION}.tar.gz"

PYTHON="$MS_RUNTIMES_DIR/python-$PYTHON_VERSION/bin/python3"
if [[ ! -x "$PYTHON" ]]; then
    "$MS_SCRIPTS_DIR/fetch-python-runtime.sh" "$PYTHON_VERSION"
fi

ms_log "solver (Byparr $VERSION)"

archive="$MS_DOWNLOADS_DIR/solver/$(basename "$URL")"
dest="$MS_COMPONENTS_DIR/solver/$VERSION"

pinned="$(ms_lock_artifact_sha solver "$(basename "$URL")")"
ms_download "$URL" "$archive" "$pinned"
sha256="$(ms_sha256 "$archive")"

if [[ ! -d "$dest/app" || "${MS_FORCE:-0}" == "1" ]]; then
    tmp="$MS_VENDOR_DIR/.tmp/solver.$$"
    ms_extract "$archive" "$tmp"
    payload="$(ms_payload_root "$tmp")"
    ms_install_payload "$payload" "$dest/app"
    /bin/rm -rf "$tmp"
    ms_step "source staged at ${dest#$MS_ROOT/}/app"
fi

/usr/bin/python3 "$MS_SCRIPTS_DIR/lib/patch-byparr.py" "$dest/app"

if [[ ! -d "$dest/lib" || "${MS_FORCE:-0}" == "1" ]]; then
    ms_step "installing Python wheels"
    /bin/rm -rf "$dest/lib"
    /bin/mkdir -p "$dest/lib"

    # Pin the same set as Byparr's pyproject.toml. `fastapi[standard]` is
    # replaced with plain fastapi+uvicorn: the optional speedups (uvloop,
    # httptools) are not required and lag behind new CPython releases.
    requirements="$MS_VENDOR_DIR/.tmp/byparr-requirements.$$"
    cat > "$requirements" <<'REQ'
fastapi==0.162.*
uvicorn
invisible-playwright==0.45.0
invisible-core==55.50.0
playwright==1.64.*
playwright-captcha==0.1.*
pydantic==2.*
pydantic-settings==2.*
trafilatura==2.3.*
tzlocal==5.*
REQ

    "$PYTHON" -m pip install \
        --disable-pip-version-check \
        --no-warn-script-location \
        --only-binary=:all: \
        --upgrade \
        --target "$dest/lib" \
        -r "$requirements"
    /bin/rm -f "$requirements"
    /bin/rm -rf "$dest/lib/bin"
fi

browsers_ready=0
if [[ -d "$dest/browsers" ]] && [[ -n "$(/bin/ls -A "$dest/browsers" 2>/dev/null)" ]]; then
    browsers_ready=1
fi

if [[ "$browsers_ready" -eq 0 || "${MS_FORCE:-0}" == "1" ]]; then
    ms_step "installing Playwright Chromium"
    /bin/rm -rf "$dest/browsers"
    /usr/bin/env \
        PYTHONPATH="$dest/lib" \
        PLAYWRIGHT_BROWSERS_PATH="$dest/browsers" \
        "$PYTHON" -m playwright install chromium
fi

cat > "$dest/solver" <<'LAUNCHER'
#!/bin/sh
set -eu

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$DIR/../../.." && pwd)

PY=""
for base in "$ROOT/Runtimes" "$ROOT/runtimes"; do
    if [ -x "$base/python-3.14.10/bin/python3" ]; then
        PY="$base/python-3.14.10/bin/python3"
        break
    fi
done
if [ -z "$PY" ]; then
    echo "solver: bundled CPython 3.14.10 not found under $ROOT" >&2
    exit 1
fi

: "${HOST:=127.0.0.1}"
: "${PORT:=8191}"
export HOST PORT
export PYTHONNOUSERSITE=1
export PYTHONDONTWRITEBYTECODE=1
export PYTHONPATH="$DIR/lib"
export PLAYWRIGHT_BROWSERS_PATH="$DIR/browsers"
# GeoIP and font state are written at runtime. Keep them outside the signed
# bundle: a write into Contents/Resources invalidates the app signature.
: "${MEDIASTACK_CACHE_DIR:=${TMPDIR:-/tmp}/mediastack-solver-cache}"
SOLVER_CACHE_DIR="$MEDIASTACK_CACHE_DIR/playwright"
/bin/mkdir -p "$SOLVER_CACHE_DIR"
export INVISIBLE_PLAYWRIGHT_CACHE_DIR="$SOLVER_CACHE_DIR"

exec "$PY" -u -s "$DIR/app/main.py" "$@"
LAUNCHER
/bin/chmod 755 "$dest/solver"

ms_adhoc_sign_tree "$dest"

ms_smoke_http 8191 /docs 240 "200" "$dest/solver"

ms_lock_component solver "$VERSION" "solver/$VERSION" "$URL" "$sha256" archive

ms_log "done"
