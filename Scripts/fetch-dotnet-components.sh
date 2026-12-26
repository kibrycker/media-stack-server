#!/usr/bin/env bash
#
# Загрузка самодостаточных серверных .NET контентов: Jellyfin, Sonarr, Radarr
# и Prowlarr (macOS arm64). .NET SDK не требуется: каждый архив уже содержит
# собственный рантайм, а для Jellyfin — готовый веб-клиент.
#
# Использование:
#   Scripts/fetch-dotnet-components.sh [component ...]
#
# Без аргументов раскладываются все четыре компонента. Передайте id, чтобы
# обновить подмножество, например `Scripts/fetch-dotnet-components.sh jellyfin`.
#
# Переменные окружения:
#   MS_FORCE=1      повторно распаковать, даже если целевой каталог существует
#   MS_SKIP_SMOKE=1 пропустить smoke-тесты `--version`

set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

ms_require_cmd curl tar shasum awk python3 lipo otool

# id|версия|URL архива|исполняемый файл|ожидаемый вывод --version|порт готовности
COMPONENTS=(
    "jellyfin|12.4|https://repo.jellyfin.org/files/server/macos/stable/v12.4/arm64/jellyfin_12.4-arm64.tar.xz|jellyfin|Jellyfin.Server 12.4.0.0|8096"
    "sonarr|4.0.20.3014|https://github.com/Sonarr/Sonarr/releases/download/v4.0.20.3014/Sonarr.main.4.0.20.3014.osx-arm64.tar.gz|Sonarr|4.0.20.3014|8989"
    "radarr|7.0.3.10918|https://github.com/Radarr/Radarr/releases/download/v7.0.3.10918/Radarr.master.7.0.3.10918.osx-core-arm64.tar.gz|Radarr|7.0.3.10918|7878"
    "prowlarr|3.1.0.5799|https://github.com/Prowlarr/Prowlarr/releases/download/v3.1.0.5799/Prowlarr.master.3.1.0.5799.osx-core-arm64.tar.gz|Prowlarr|3.1.0.5799|9696"
)

# Серверы *arr не реализуют `--version`: неизвестные аргументы они трактуют
# как «запустить сервер». Проверяем их запуском с приватным каталогом данных
# и ожиданием `/ping`, затем сверяем версию в логе запуска.
smoke_arr() {
    local id="$1" exe="$2" version="$3" port="$4"
    [[ "${MS_SKIP_SMOKE:-0}" == "1" ]] && return 0

    local tmp pid i code
    tmp="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/mediastack-$id.XXXXXX")"

    /usr/bin/env -i \
        PATH=/usr/bin:/bin:/usr/sbin:/sbin \
        HOME="$tmp" TMPDIR="$tmp" \
        "$exe" --nobrowser --data "$tmp/data" >"$tmp/log" 2>&1 &
    pid=$!

    code=""
    i=0
    while [[ "$i" -lt 120 ]]; do
        if ! kill -0 "$pid" 2>/dev/null; then
            break
        fi
        code="$(/usr/bin/curl -s -o /dev/null -w '%{http_code}' --max-time 2 \
            "http://127.0.0.1:$port/ping" || true)"
        [[ "$code" == "200" ]] && break
        /bin/sleep 1
        i=$((i + 1))
    done

    if [[ "$code" != "200" ]]; then
        ms_stop_process "$pid"
        ms_warn "$id smoke log:"
        /usr/bin/tail -n 30 "$tmp/log" >&2 || true
        /bin/rm -rf "$tmp"
        ms_die "$id did not become ready on 127.0.0.1:$port"
    fi

    if ! /usr/bin/grep -q "Version $version" "$tmp/log"; then
        ms_stop_process "$pid"
        ms_warn "$id smoke log:"
        /usr/bin/tail -n 30 "$tmp/log" >&2 || true
        /bin/rm -rf "$tmp"
        ms_die "$id startup log does not mention version $version"
    fi

    ms_step "$(/usr/bin/grep -m 1 "Version $version" "$tmp/log" \
        | /usr/bin/sed -E 's/^\[[^]]*\] //')"

    ms_stop_process "$pid"
    /bin/rm -rf "$tmp"
}

requested=("$@")
is_requested() {
    local id="$1" candidate
    [[ ${#requested[@]} -eq 0 ]] && return 0
    for candidate in ${requested[@]+"${requested[@]}"}; do
        [[ "$candidate" == "$id" ]] && return 0
    done
    return 1
}

for spec in "${COMPONENTS[@]}"; do
    IFS='|' read -r id version url executable expected port <<< "$spec"
    is_requested "$id" || continue

    ms_log "$id $version"

    archive="$MS_DOWNLOADS_DIR/$id/$(basename "$url")"
    dest="$MS_COMPONENTS_DIR/$id/$version"
    pinned="$(ms_lock_artifact_sha "$id" "$(basename "$url")")"

    ms_download "$url" "$archive" "$pinned"
    sha256="$(ms_sha256 "$archive")"

    if [[ -x "$dest/$executable" && "${MS_FORCE:-0}" != "1" ]]; then
        ms_step "already staged at ${dest#$MS_ROOT/}"
    else
        tmp="$MS_VENDOR_DIR/.tmp/$id.$$"
        ms_extract "$archive" "$tmp"
        payload="$(ms_payload_root "$tmp")"
        ms_install_payload "$payload" "$dest"
        /bin/rm -rf "$tmp"
        ms_step "staged ${dest#$MS_ROOT/}"
    fi

    [[ -f "$dest/$executable" ]] \
        || ms_die "$id: executable '$executable' not found in $dest"

    ms_assert_arm64 "$dest/$executable" "$id/$executable"
    ms_assert_portable "$dest/$executable" "$id/$executable"
    ms_adhoc_sign_tree "$dest"

    if [[ "$id" == "jellyfin" ]]; then
        # Jellyfin печатает версию в stderr и завершается с кодом 1.
        MS_SMOKE_ALLOW_NONZERO=1 ms_smoke_version "$dest/$executable" "$expected"
    else
        smoke_arr "$id" "$dest/$executable" "$version" "$port"
    fi

    ms_lock_component "$id" "$version" "$id/$version" "$url" "$sha256" archive
done

ms_log "done"
