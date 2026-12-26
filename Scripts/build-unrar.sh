#!/usr/bin/env bash
#
# Сборка arm64-версии `unrar`, которую ожидает Bazarr, в
# app/bin/MacOSX/arm64/unrar/.
#
# В Bazarr 1.6.2 артефакт unrar под x86_64 указан под собственным ключом arm64
# в binaries.json и поставляется в каталоге arm64. На Mac с Apple Silicon без
# Rosetta init_binaries() падает при старте:
#
#   OSError: [Errno 86] Bad CPU type in executable: .../arm64/unrar/unrar
#
# Поэтому мы компилируем unrar из официальных исходников RARLAB и переписываем
# контрольную сумму в binaries.json, чтобы Bazarr использовал локальный бинарник
# и никогда не скачивал сборку под Intel.
#
# Структура:
#   Vendor/components/bazarr/<version>/app/bin/MacOSX/arm64/unrar/
#     unrar        arm64-сборка из исходников
#     license.txt  лицензия апстрима, идёт рядом с бинарником
#
# Использование:
#   Scripts/build-unrar.sh

set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

UNRAR_VERSION="7.3.2"
URL="https://www.rarlab.com/rar/unrarsrc-${UNRAR_VERSION}.tar.gz"

ms_require_cmd curl tar make c++ lipo codesign python3

bazarr_version="$(/usr/bin/python3 - "$MS_LOCK_FILE" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    data = json.load(handle)
print(next(item["version"] for item in data["components"] if item["id"] == "bazarr"))
PY
)"

dest="$MS_COMPONENTS_DIR/bazarr/$bazarr_version/app/bin/MacOSX/arm64/unrar"
binary="$dest/unrar"

if [[ ! -d "$dest" ]]; then
    ms_die "Bazarr payload is not staged ($dest); run Scripts/build-bazarr.sh first"
fi

ms_log "unrar $UNRAR_VERSION for Bazarr $bazarr_version"

archive="$MS_DOWNLOADS_DIR/unrar/$(basename "$URL")"

if [[ -x "$binary" && "${MS_FORCE:-0}" != "1" ]] \
    && [[ "$(/usr/bin/lipo -archs "$binary" 2>/dev/null || true)" == "arm64" ]]; then
    ms_step "arm64 unrar already staged"
else
    pinned="$(ms_lock_artifact_sha bazarr "$(basename "$URL")")"
    ms_download "$URL" "$archive" "$pinned"

    tmp="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/mediastack-unrar.XXXXXX")"
    trap '/bin/rm -rf "$tmp"' EXIT

    ms_extract "$archive" "$tmp/src"
    src="$tmp/src/unrar"
    [[ -d "$src" ]] || ms_die "unexpected unrar source layout in $(basename "$archive")"

    jobs="$(/usr/sbin/sysctl -n hw.ncpu 2>/dev/null || echo 4)"
    (
        cd "$src"
        /usr/bin/make -j"$jobs" >"$tmp/build.log" 2>&1
    ) || {
        /bin/cat "$tmp/build.log" >&2
        ms_die "unrar build failed"
    }

    archs="$(/usr/bin/lipo -archs "$src/unrar" 2>/dev/null || true)"
    [[ "$archs" == "arm64" ]] || ms_die "unrar build is '$archs', expected arm64"

    /bin/mkdir -p "$dest"
    /usr/bin/ditto "$src/unrar" "$binary"
    /bin/chmod 755 "$binary"
    for license in license.txt LICENCE.txt; do
        if [[ -f "$src/$license" ]]; then
            /usr/bin/ditto "$src/$license" "$dest/license.txt"
            break
        fi
    done
    /usr/bin/xattr -c "$binary" 2>/dev/null || true

    banner="$("$binary" 2>&1 | /usr/bin/grep -m 1 'UNRAR' || true)"
    [[ -n "$banner" ]] || ms_die "unrar does not run"

    ms_step "arm64 unrar staged at ${dest#$MS_ROOT/}"
fi

# Фиксируем тарболл с исходниками, чтобы сборка была воспроизводимой, а его
# запись попадала в NOTICE.
if [[ ! -f "$archive" ]]; then
    ms_download "$URL" "$archive" "$(ms_lock_artifact_sha bazarr "$(basename "$URL")")"
fi
ms_lock_add_artifact bazarr "$URL" "$(ms_sha256 "$archive")" archive

# Bazarr отклоняет локальный бинарник, чей md5 отличается от binaries.json, и
# скачал бы сборку апстрима под x86_64 в бандл. Контрольную сумму нельзя
# надёжно зафиксировать: каждый проход codesign переписывает бинарник и меняет
# его md5. Поэтому удаляем запись arm64 и даём лаунчеру добавить каталог
# бандла в PATH — utilities/binaries.py проверяет PATH до обращения к файлу.
/usr/bin/python3 - "$MS_COMPONENTS_DIR/bazarr/$bazarr_version/app/bazarr/utilities/binaries.json" <<'PY'
import json
import pathlib
import sys

manifest = pathlib.Path(sys.argv[1])
data = json.loads(manifest.read_text(encoding="utf-8"))
kept = [
    item for item in data
    if not (
        item.get("system") == "MacOSX"
        and item.get("machine") == "arm64"
        and item.get("name") == "unrar"
    )
]
if len(kept) == len(data):
    print("no MacOSX/arm64/unrar entry to drop")
else:
    manifest.write_text(json.dumps(kept, indent=4) + "\n", encoding="utf-8")
    print(f"dropped {len(data) - len(kept)} MacOSX/arm64/unrar entry")
PY

ms_log "done"
