#!/usr/bin/env bash
#
# Раскладка Bazarr 1.6.2: архив исходников апстрима + набор чистых wheel,
# установленных в каталог компонента, на общем рантайме CPython 3.12.
#
# Структура:
#   Vendor/components/bazarr/1.6.2/
#     app/       исходники Bazarr (bazarr.py, bazarr/, libs/)
#     lib/       пакеты из pip --target
#     bazarr     лаунчер (определяет рантайм и ffmpeg относительно себя)
#
# Использование:
#   Scripts/build-bazarr.sh

set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

ms_require_cmd curl unzip shasum awk python3 lipo otool codesign

VERSION="1.6.2"
PYTHON_VERSION="3.12.16"
URL="https://github.com/morpheus65535/bazarr/releases/download/v${VERSION}/bazarr.zip"

PYTHON="$MS_RUNTIMES_DIR/python-$PYTHON_VERSION/bin/python3"
if [[ ! -x "$PYTHON" ]]; then
    "$MS_SCRIPTS_DIR/fetch-python-runtime.sh" "$PYTHON_VERSION"
fi

ms_log "bazarr $VERSION"

archive="$MS_DOWNLOADS_DIR/bazarr/$(basename "$URL")"
dest="$MS_COMPONENTS_DIR/bazarr/$VERSION"

pinned="$(ms_lock_artifact_sha bazarr "$(basename "$URL")")"
ms_download "$URL" "$archive" "$pinned"
sha256="$(ms_sha256 "$archive")"

if [[ -x "$dest/bazarr" && "${MS_FORCE:-0}" != "1" ]]; then
    ms_step "already staged at ${dest#$MS_ROOT/}"
else
    tmp="$MS_VENDOR_DIR/.tmp/bazarr.$$"
    ms_extract "$archive" "$tmp"
    ms_install_payload "$tmp" "$dest/app"
    /bin/rm -rf "$tmp"
    ms_step "source staged at ${dest#$MS_ROOT/}/app"
fi

# Только wheel: сборка из исходников потребовала бы компилятор и могла бы
# слинковаться с Homebrew.
if [[ ! -d "$dest/lib" || "${MS_FORCE:-0}" == "1" ]]; then
    ms_step "installing Python wheels"
    /bin/rm -rf "$dest/lib"
    /bin/mkdir -p "$dest/lib"
    "$PYTHON" -m pip install \
        --disable-pip-version-check \
        --no-warn-script-location \
        --only-binary=:all: \
        --upgrade \
        --target "$dest/lib" \
        -r "$dest/app/requirements.txt"
    # Консольные скрипты, созданные pip, содержат абсолютные shebang; Bazarr их
    # не использует, и они не должны попасть в бандл.
    /bin/rm -rf "$dest/lib/bin"
fi

# Блокирует ли Bazarr свой старт вызовами в GitHub/CDN: объявления
# скачиваются дважды, информация о релизе дважды, каждый раз с таймаутом
# 15–30 с. Без интернета — обычного состояния для медиасервера — эти ожидания
# одни превышают бюджет готовности. Заставляем их быстро падать: они питают
# лишь баннер объявлений и бейдж обновления.
/usr/bin/python3 - "$dest/app" <<'PY'
import pathlib
import sys

app = pathlib.Path(sys.argv[1])
patches = [
    (app / "bazarr/app/announcements.py", "timeout=30", "timeout=(2, 5)", 2),
    (app / "bazarr/app/check_update.py", "timeout=15", "timeout=(2, 5)", 1),
]
for path, old, new, expected in patches:
    text = path.read_text(encoding="utf-8")
    if new in text:
        continue
    count = text.count(old)
    if count != expected:
        raise SystemExit(f"{path.name}: expected {expected} x '{old}', found {count}")
    path.write_text(text.replace(old, new), encoding="utf-8")
    print(f"patched {path.name}: {count} x {old} -> {new}")
PY

cat > "$dest/bazarr" <<'LAUNCHER'
#!/bin/sh
set -eu

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$DIR/../../.." && pwd)

PY=""
for base in "$ROOT/Runtimes" "$ROOT/runtimes"; do
    if [ -x "$base/python-3.12.16/bin/python3" ]; then
        PY="$base/python-3.12.16/bin/python3"
        break
    fi
done
if [ -z "$PY" ]; then
    echo "bazarr: bundled CPython 3.12.16 not found under $ROOT" >&2
    exit 1
fi

for base in "$ROOT/Tools" "$ROOT/tools"; do
    if [ -d "$base/ffmpeg" ]; then
        FFMPEG_BIN=$(/bin/ls -d "$base"/ffmpeg/*/bin 2>/dev/null | /usr/bin/head -n 1 || true)
        if [ -n "$FFMPEG_BIN" ]; then
            PATH="$FFMPEG_BIN:$PATH"
        fi
        break
    fi
done

# Bazarr ищет unrar в PATH первым и затем пропускает путь проверки контрольной
# суммы/загрузки в utilities/binaries.py. Бандлированный arm64 unrar лежит
# внутри компонента; помещение его в начало PATH не даёт Bazarr перекачивать
# апстримовую сборку x86_64, которая не работает без Rosetta.
UNRAR_DIR="$DIR/app/bin/MacOSX/arm64/unrar"
if [ -d "$UNRAR_DIR" ]; then
    PATH="$UNRAR_DIR:$PATH"
fi

export PATH
export PYTHONNOUSERSITE=1
export PYTHONDONTWRITEBYTECODE=1
export PYTHONPATH="$DIR/lib${PYTHONPATH:+:$PYTHONPATH}"

exec "$PY" -u -s "$DIR/app/bazarr.py" "$@"
LAUNCHER
/bin/chmod 755 "$dest/bazarr"

# В Bazarr поставляется x86_64-версия unrar в bin/MacOSX/arm64, и на Apple
# Silicon без Rosetta она падает при старте. Заменяем её нативной сборкой
# перед подписью.
"$MS_SCRIPTS_DIR/build-unrar.sh"

ms_adhoc_sign_tree "$dest"

tmp_config="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/bazarr-config.XXXXXX")"
/bin/mkdir -p "$tmp_config/config"
ms_smoke_http 6767 / 240 "200 302" \
    "$dest/bazarr" -c "$tmp_config/config" -p 6767 --no-update
/bin/rm -rf "$tmp_config"

ms_lock_component bazarr "$VERSION" "bazarr/$VERSION" "$URL" "$sha256" archive

ms_log "done"
