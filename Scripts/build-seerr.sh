#!/usr/bin/env bash
#
# Сборка Seerr 3.5.2 из исходников и раскладка продакшн-дерева.
#
# Seerr — приложение Next.js + Express. Продакшн-дерево повторяет официальный
# Docker-образ: скомпилированные `dist/`, `.next/`, `public/` и обрезанный
# продакшн `node_modules/`, работающие на общем рантайме Node.js 22.
#
# Структура:
#   Vendor/components/seerr/3.5.2/
#     app/       продакшн-дерево
#     seerr      лаунчер (определяет рантайм относительно себя)
#
# Использование:
#   Scripts/build-seerr.sh

set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

ms_require_cmd curl tar shasum awk python3 lipo otool codesign make

VERSION="3.5.2"
NODE_VERSION="22.23.5"
PNPM_VERSION="10.24.0"
# Seerr 3.5.2 фиксирует next 16.4.2, на который распространяются advisory из
# GHSA, исправленные в 16.4.6 (средняя серьёзность: утечки кэша, обход SVG,
# утечка cookie).
NEXT_VERSION="16.4.6"

URL="https://github.com/seerr-team/seerr/archive/refs/tags/v$VERSION.tar.gz"
PNPM_URL="https://github.com/pnpm/pnpm/releases/download/v$PNPM_VERSION/pnpm-macos-arm64"

NODE_DIR="$MS_RUNTIMES_DIR/node-$NODE_VERSION"
if [[ ! -x "$NODE_DIR/bin/node" ]]; then
    "$MS_SCRIPTS_DIR/fetch-node-runtime.sh"
fi
NODE_BIN="$NODE_DIR/bin/node"

BUILD_ROOT="$MS_VENDOR_DIR/build/seerr"
PNPM_HOME="$BUILD_ROOT/pnpm-home"
PNPM="$PNPM_HOME/pnpm"

ms_log "seerr $VERSION"

archive="$MS_DOWNLOADS_DIR/seerr/$(basename "$URL")"
pnpm_archive="$MS_DOWNLOADS_DIR/seerr/pnpm-macos-arm64-$PNPM_VERSION"
dest="$MS_COMPONENTS_DIR/seerr/$VERSION"

ms_download "$URL" "$archive" "$(ms_lock_artifact_sha seerr "$(basename "$URL")")"
sha256="$(ms_sha256 "$archive")"

ms_download "$PNPM_URL" "$pnpm_archive" "$(ms_lock_artifact_sha seerr "pnpm-macos-arm64")"
/bin/mkdir -p "$PNPM_HOME"
/bin/cp "$pnpm_archive" "$PNPM"
/bin/chmod 755 "$PNPM"
ms_assert_arm64 "$PNPM" "pnpm"
ms_adhoc_sign_tree "$PNPM_HOME"

export PATH="$NODE_DIR/bin:$PNPM_HOME:/usr/bin:/bin:/usr/sbin:/sbin"
export PNPM_HOME
export XDG_DATA_HOME="$BUILD_ROOT/xdg/data"
export XDG_CACHE_HOME="$BUILD_ROOT/xdg/cache"
export XDG_STATE_HOME="$BUILD_ROOT/xdg/state"
export XDG_CONFIG_HOME="$BUILD_ROOT/xdg/config"
export CI=true
export CYPRESS_INSTALL_BINARY=0
export COMMIT_TAG="v$VERSION"
export NEXT_TELEMETRY_DISABLED=1
export npm_config_update_notifier=false

if [[ -d "$dest/app" && "${MS_FORCE:-0}" != "1" ]]; then
    ms_step "already staged at ${dest#$MS_ROOT/}"
else
    work="$BUILD_ROOT/src"
    /bin/rm -rf "$work" "$BUILD_ROOT/.pnpm-store"
    /bin/mkdir -p "$work"

    ms_step "extracting source"
    tmp="$BUILD_ROOT/unpack"
    ms_extract "$archive" "$tmp"
    payload="$(ms_payload_root "$tmp")"
    /usr/bin/ditto "$payload" "$work"
    /bin/rm -rf "$tmp"

    ms_step "applying Next.js security pin ($NEXT_VERSION)"
    (
        cd "$work"
        current="$("$NODE_BIN" -p 'require("./package.json").dependencies.next')"
        if [[ "$current" != "$NEXT_VERSION" ]]; then
            "$PNPM" up "next@$NEXT_VERSION" --lockfile-only \
                --store-dir "$BUILD_ROOT/.pnpm-store"
        fi
    ) >"$BUILD_ROOT/upgrade.log" 2>&1 || {
        /usr/bin/tail -n 40 "$BUILD_ROOT/upgrade.log" >&2
        ms_die "Next.js security pin failed"
    }

    ms_step "pnpm $("$PNPM" --version) install"
    (
        cd "$work"
        "$PNPM" install --frozen-lockfile --store-dir "$BUILD_ROOT/.pnpm-store"
    ) >"$BUILD_ROOT/install.log" 2>&1 || {
        /usr/bin/tail -n 60 "$BUILD_ROOT/install.log" >&2
        ms_die "pnpm install failed"
    }

    ms_step "next build + server build"
    (
        cd "$work"
        "$PNPM" build
    ) >"$BUILD_ROOT/build.log" 2>&1 || {
        /usr/bin/tail -n 60 "$BUILD_ROOT/build.log" >&2
        ms_die "seerr build failed"
    }

    ms_step "pruning to production dependencies"
    (
        cd "$work"
        "$PNPM" install --prod --frozen-lockfile --store-dir "$BUILD_ROOT/.pnpm-store"
    ) >"$BUILD_ROOT/prune.log" 2>&1 || {
        /usr/bin/tail -n 60 "$BUILD_ROOT/prune.log" >&2
        ms_die "pnpm prune failed"
    }

    # Повторяем официальный Docker-образ: без исходников, без тулчейна
    # сборки, без source maps и без кэшей.
    /bin/rm -rf "$work/src" "$work/server" "$work/cypress" "$work/tests" \
        "$work/.github" "$work/.vscode" "$work/.git" "$work/.next/cache"
    /usr/bin/find "$work/.next" "$work/dist" -name '*.map' -delete 2>/dev/null || true
    /bin/rm -rf "$work/node_modules/.pnpm"/@next+swc-* \
        "$work/node_modules/.pnpm"/@swc+core* \
        "$work/node_modules/.pnpm"/ts-node@* \
        "$work/node_modules/.pnpm"/typescript@* 2>/dev/null || true

    printf '{"commitTag":"v%s"}\n' "$VERSION" >"$work/committag.json"

    /bin/rm -rf "$dest"
    /bin/mkdir -p "$dest"
    /bin/mv "$work" "$dest/app"
    ms_step "staged ${dest#$MS_ROOT/}/app"
fi

# Seerr обращается к api.github.com за бейджем версии. Без интернета —
# обычного состояния для медиасервера — у axios здесь нет таймаута, и запрос
# может зависнуть больше чем на минуту, что останавливает UI и эндпоинт
# /status. Задаём клиенту GitHub ограниченный таймаут и отключаем проверку
# обновлений на свежих установках; пользователь всё ещё может включить её в
# настройках.
/usr/bin/python3 - "$dest/app" <<'PY'
import pathlib
import sys

app = pathlib.Path(sys.argv[1])
patches = [
    (app / "dist/lib/settings/index.js", "versionCheck: true,", "versionCheck: false,", 1),
    (
        app / "dist/api/github.js",
        "            nodeCache: cache_1.default.getCache('github').data,\n        });",
        "            nodeCache: cache_1.default.getCache('github').data,\n            timeout: 10000,\n        });",
        1,
    ),
    (
        app / "dist/utils/customProxyAgent.js",
        "await axios_1.default.head('https://www.google.com', { timeout: 5000 });",
        "await axios_1.default.head('https://www.google.com', {\n            timeout: 5000,\n            signal: AbortSignal.timeout(5000),\n        });",
        1,
    ),
    (
        app / "dist/api/github.js",
        "            const data = await this.get('/repos/seerr-team/seerr/releases', {\n                params: {\n                    per_page: take,\n                },\n            });",
        "            const data = await this.get('/repos/seerr-team/seerr/releases', {\n                params: {\n                    per_page: take,\n                },\n                signal: AbortSignal.timeout(10000),\n            });",
        1,
    ),
    (
        app / "dist/api/github.js",
        "            const data = await this.get('/repos/seerr-team/seerr/commits', {\n                params: {\n                    per_page: take,\n                    branch,\n                },\n            });",
        "            const data = await this.get('/repos/seerr-team/seerr/commits', {\n                params: {\n                    per_page: take,\n                    branch,\n                },\n                signal: AbortSignal.timeout(10000),\n            });",
        1,
    ),
]
for path, old, new, expected in patches:
    text = path.read_text(encoding="utf-8")
    if new in text:
        continue
    count = text.count(old)
    if count != expected:
        raise SystemExit(f"{path.name}: expected {expected} x match, found {count}")
    path.write_text(text.replace(old, new), encoding="utf-8")
    print(f"patched {path.name}")
PY

# Некоторые npm-пакеты поставляют готовые нативные модули для каждой ОС и
# архитектуры. Бандл только под arm64, поэтому неподходящие макосные
# prebuilds — лишний вес, и они не пройдут аудит переносимости.
/usr/bin/find "$dest/app/node_modules" \
    -type d -path '*prebuilds/darwin-x64' -prune -exec /bin/rm -rf {} + \
    2>/dev/null || true

cat > "$dest/seerr" <<'LAUNCHER'
#!/bin/sh
set -eu

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$DIR/../../.." && pwd)

NODE=""
for base in "$ROOT/Runtimes" "$ROOT/runtimes"; do
    if [ -x "$base/node-22.23.5/bin/node" ]; then
        NODE="$base/node-22.23.5/bin/node"
        break
    fi
done
if [ -z "$NODE" ]; then
    echo "seerr: bundled Node.js 22.23.5 not found under $ROOT" >&2
    exit 1
fi

: "${PORT:=5055}"
: "${CONFIG_DIRECTORY:=$HOME/Library/Application Support/MediaStack/data/seerr}"

/bin/mkdir -p "$CONFIG_DIRECTORY"
export NODE_ENV=production
export PORT CONFIG_DIRECTORY

cd "$DIR/app"
exec "$NODE" dist/index.js
LAUNCHER
/bin/chmod 755 "$dest/seerr"

ms_adhoc_sign_tree "$dest"

ms_smoke_http 5055 /api/v1/status/appdata 300 "200" "$dest/seerr"

ms_lock_component seerr "$VERSION" "seerr/$VERSION" "$URL" "$sha256" archive

ms_log "done"
