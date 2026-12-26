#!/usr/bin/env bash
#
# Сборка демона Transmission 4.1.4 (daemon + RPC) из исходников со статическими
# зависимостями.
#
# Официальной сборки демона для macOS arm64 нет: в релизном DMG только
# GUI-приложение, а бутылки Homebrew ссылаются на /opt/homebrew. Поэтому этот
# скрипт собирает OpenSSL, libevent и curl в статические библиотеки в приватный
# префикс и линкует transmission-daemon с ними. Результат зависит только от
# системных framework'ов и libSystem.
#
# Ресурсы Web UI берутся из официального, прошедшего notarization, бандла
# Transmission.app (Contents/Resources/public_html), так как в исходном тарболле
# нет собранного веб-клиента.
#
# Структура:
#   Vendor/components/transmission/4.1.4/
#     transmission-daemon
#     web/            веб-клиент (TRANSMISSION_WEB_HOME)
#     COPYING
#
# Использование:
#   Scripts/build-transmission.sh

set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

ms_require_cmd curl tar shasum awk python3 lipo otool codesign \
    cmake make perl clang hdiutil ditto

VERSION="4.1.4"
OPENSSL_VERSION="3.5.9"
LIBEVENT_VERSION="2.1.12-stable"
CURL_VERSION="8.23.0"

export MACOSX_DEPLOYMENT_TARGET="14.0"

BUILD_ROOT="$MS_VENDOR_DIR/build/transmission"
DEPS_PREFIX="$BUILD_ROOT/deps"
SRC_ROOT="$BUILD_ROOT/src"
STAMP="$DEPS_PREFIX/.stamp"
STAMP_VALUE="openssl-$OPENSSL_VERSION libevent-$LIBEVENT_VERSION curl-$CURL_VERSION"

TRANSMISSION_URL="https://github.com/transmission/transmission/releases/download/$VERSION/transmission-$VERSION.tar.xz"
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz"
LIBEVENT_URL="https://github.com/libevent/libevent/releases/download/release-$LIBEVENT_VERSION/libevent-$LIBEVENT_VERSION.tar.gz"
CURL_URL="https://curl.se/download/curl-$CURL_VERSION.tar.xz"
DMG_URL="https://github.com/transmission/transmission/releases/download/$VERSION/Transmission-$VERSION.dmg"

ms_log "transmission $VERSION (static dependencies)"

jobs="$(/usr/sbin/sysctl -n hw.ncpu)"

# Забираем контрольные суммы у апстрима, где они опубликованы; иначе файл
# блокировки фиксирует архив (TOFU при первом запуске).
published_sha() {
    local url="$1" file
    file="$(/usr/bin/curl -fsSL --max-time 60 "$url" 2>/dev/null || true)"
    [[ -z "$file" ]] && return 0
    printf '%s' "$file" | /usr/bin/awk '{print $1; exit}'
}

openssl_sha="$(published_sha "$OPENSSL_URL.sha256")"
[[ -n "$openssl_sha" ]] || openssl_sha="$(ms_lock_artifact_sha transmission "openssl-$OPENSSL_VERSION.tar.gz")"
curl_sha="$(ms_lock_artifact_sha transmission "curl-$CURL_VERSION.tar.xz")"
libevent_sha="$(ms_lock_artifact_sha transmission "libevent-$LIBEVENT_VERSION.tar.gz")"
transmission_sha="$(ms_lock_artifact_sha transmission "transmission-$VERSION.tar.xz")"
dmg_sha="$(ms_lock_artifact_sha transmission "Transmission-$VERSION.dmg")"

openssl_archive="$MS_DOWNLOADS_DIR/transmission/$(basename "$OPENSSL_URL")"
libevent_archive="$MS_DOWNLOADS_DIR/transmission/$(basename "$LIBEVENT_URL")"
curl_archive="$MS_DOWNLOADS_DIR/transmission/$(basename "$CURL_URL")"
transmission_archive="$MS_DOWNLOADS_DIR/transmission/$(basename "$TRANSMISSION_URL")"
dmg_archive="$MS_DOWNLOADS_DIR/transmission/$(basename "$DMG_URL")"

ms_download "$OPENSSL_URL" "$openssl_archive" "$openssl_sha"
ms_download "$LIBEVENT_URL" "$libevent_archive" "$libevent_sha"
ms_download "$CURL_URL" "$curl_archive" "$curl_sha"
ms_download "$TRANSMISSION_URL" "$transmission_archive" "$transmission_sha"
ms_download "$DMG_URL" "$dmg_archive" "$dmg_sha"

/bin/mkdir -p "$SRC_ROOT" "$DEPS_PREFIX"

if [[ "$(cat "$STAMP" 2>/dev/null || true)" == "$STAMP_VALUE" && "${MS_FORCE:-0}" != "1" ]]; then
    ms_step "static dependencies already built"
else
    /bin/rm -rf "$SRC_ROOT/openssl" "$SRC_ROOT/libevent" "$SRC_ROOT/curl" "$DEPS_PREFIX"
    /bin/mkdir -p "$DEPS_PREFIX"

    ms_step "building OpenSSL $OPENSSL_VERSION"
    ms_extract "$openssl_archive" "$SRC_ROOT/openssl"
    src="$(ms_payload_root "$SRC_ROOT/openssl")"
    (
        cd "$src"
        ./Configure darwin64-arm64-cc no-shared no-tests no-legacy \
            --prefix="$DEPS_PREFIX" --openssldir="$DEPS_PREFIX/ssl"
        make -j"$jobs" build_sw
        make install_sw
    ) >"$BUILD_ROOT/openssl.log" 2>&1 || {
        /usr/bin/tail -n 40 "$BUILD_ROOT/openssl.log" >&2
        ms_die "OpenSSL build failed"
    }
    ms_step "OpenSSL installed"

    ms_step "building libevent $LIBEVENT_VERSION"
    ms_extract "$libevent_archive" "$SRC_ROOT/libevent"
    src="$(ms_payload_root "$SRC_ROOT/libevent")"
    (
        cd "$src"
        ./configure --prefix="$DEPS_PREFIX" --disable-shared --enable-static \
            --disable-openssl --disable-samples --disable-tests --disable-libevent-regress
        make -j"$jobs"
        make install
    ) >"$BUILD_ROOT/libevent.log" 2>&1 || {
        /usr/bin/tail -n 40 "$BUILD_ROOT/libevent.log" >&2
        ms_die "libevent build failed"
    }
    ms_step "libevent installed"

    ms_step "building curl $CURL_VERSION"
    ms_extract "$curl_archive" "$SRC_ROOT/curl"
    src="$(ms_payload_root "$SRC_ROOT/curl")"
    (
        cd "$src"
        PKG_CONFIG_PATH="" PKG_CONFIG_LIBDIR="$DEPS_PREFIX/lib/pkgconfig" \
        ./configure --prefix="$DEPS_PREFIX" \
            --disable-shared --enable-static \
            --with-openssl="$DEPS_PREFIX" --with-zlib \
            --without-libpsl --without-libidn2 --without-brotli --without-zstd \
            --without-nghttp2 --without-ngtcp2 --without-nghttp3 --without-quiche \
            --disable-ldap --disable-ldaps --disable-manual \
            --disable-ftp --disable-file --disable-dict --disable-telnet \
            --disable-tftp --disable-rtsp --disable-pop3 --disable-imap \
            --disable-smtp --disable-gopher --disable-mqtt \
            --enable-ipv6
        make -j"$jobs"
        make install
    ) >"$BUILD_ROOT/curl.log" 2>&1 || {
        /usr/bin/tail -n 40 "$BUILD_ROOT/curl.log" >&2
        ms_die "curl build failed"
    }
    ms_step "curl installed"

    printf '%s' "$STAMP_VALUE" >"$STAMP"
fi

dest="$MS_COMPONENTS_DIR/transmission/$VERSION"

if [[ -x "$dest/transmission-daemon-bin" && "${MS_FORCE:-0}" != "1" ]]; then
    ms_step "already staged at ${dest#$MS_ROOT/}"
else
    ms_step "building transmission-daemon"
    /bin/rm -rf "$SRC_ROOT/transmission"
    ms_extract "$transmission_archive" "$SRC_ROOT/transmission"
    src="$(ms_payload_root "$SRC_ROOT/transmission")"

    build_dir="$BUILD_ROOT/cmake"
    /bin/rm -rf "$build_dir"

    (
        export PKG_CONFIG_PATH="$DEPS_PREFIX/lib/pkgconfig"
        export PKG_CONFIG_LIBDIR="$DEPS_PREFIX/lib/pkgconfig:/usr/lib/pkgconfig"
        cmake -S "$src" -B "$build_dir" \
            -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_PREFIX_PATH="$DEPS_PREFIX" \
            -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" \
            -DCMAKE_EXE_LINKER_FLAGS="-lz -framework CoreFoundation -framework CoreServices -framework SystemConfiguration" \
            -DCURL_USE_STATIC_LIBS=ON \
            -DWITH_CRYPTO=openssl \
            -DENABLE_DAEMON=ON \
            -DENABLE_UTILS=OFF \
            -DENABLE_CLI=OFF \
            -DENABLE_GTK=OFF \
            -DENABLE_QT=OFF \
            -DENABLE_MAC=OFF \
            -DENABLE_TESTS=OFF \
            -DENABLE_NLS=OFF \
            -DINSTALL_WEB=OFF \
            -DINSTALL_DOC=OFF \
            -DREBUILD_WEB=OFF \
            -DUSE_SYSTEM_EVENT2=ON \
            -DUSE_SYSTEM_DEFLATE=OFF \
            -DUSE_SYSTEM_DHT=OFF \
            -DUSE_SYSTEM_MINIUPNPC=OFF \
            -DUSE_SYSTEM_NATPMP=OFF \
            -DUSE_SYSTEM_UTP=OFF \
            -DUSE_SYSTEM_B64=OFF \
            -DUSE_SYSTEM_PSL=OFF
        cmake --build "$build_dir" --target transmission-daemon -j "$jobs"
    ) >"$BUILD_ROOT/transmission.log" 2>&1 || {
        /usr/bin/tail -n 60 "$BUILD_ROOT/transmission.log" >&2
        ms_die "transmission build failed"
    }

    daemon="$build_dir/daemon/transmission-daemon"
    [[ -x "$daemon" ]] || ms_die "daemon binary not produced at $daemon"

    /bin/rm -rf "$dest"
    /bin/mkdir -p "$dest"
    /bin/cp "$daemon" "$dest/transmission-daemon-bin"
    /bin/cp "$src/COPYING" "$dest/COPYING"
    /bin/chmod 755 "$dest/transmission-daemon-bin"

    # Ресурсы веб-клиента: в тарболле нет собранной веб-сборки, а в
    # официальном бандле приложения они есть. Копируем их с read-only
    # смонтированного DMG.
    ms_step "extracting web client from official DMG"
    mnt="$BUILD_ROOT/mnt"
    /bin/mkdir -p "$mnt"
    /bin/rm -rf "$mnt"/*
    hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$dmg_archive" >/dev/null
    cleanup_mount() {
        hdiutil detach "$mnt" >/dev/null 2>&1 || true
    }
    trap cleanup_mount EXIT

    web_src="$mnt/Transmission.app/Contents/Resources/public_html"
    [[ -f "$web_src/index.html" ]] || ms_die "web client not found in Transmission.app"
    /usr/bin/ditto "$web_src" "$dest/web"
    cleanup_mount
    trap - EXIT
    /bin/rm -rf "$mnt"
fi

# В Transmission 4.1 нет флага --web-dir; демон находит веб-клиент через
# TRANSMISSION_WEB_HOME. Сохраняем стабильное публичное имя исполняемого файла.
cat > "$dest/transmission-daemon" <<'LAUNCHER'
#!/bin/sh
set -eu

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

: "${TRANSMISSION_WEB_HOME:=$DIR/web}"
export TRANSMISSION_WEB_HOME

exec "$DIR/transmission-daemon-bin" "$@"
LAUNCHER
/bin/chmod 755 "$dest/transmission-daemon"

[[ -f "$dest/web/index.html" ]] || ms_die "web client copy is incomplete"

ms_assert_arm64 "$dest/transmission-daemon-bin" "transmission-daemon-bin"
ms_assert_portable "$dest/transmission-daemon-bin" "transmission-daemon-bin"
ms_adhoc_sign_tree "$dest"

ms_smoke_command 60 "$VERSION" "$dest/transmission-daemon" --version

tmp_config="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/transmission-config.XXXXXX")"
/bin/mkdir -p "$tmp_config/config" "$tmp_config/downloads"
ms_smoke_http 9091 /transmission/web/ 120 "200" \
    "$dest/transmission-daemon" \
    --foreground \
    --config-dir "$tmp_config/config" \
    --download-dir "$tmp_config/downloads" \
    --port 9091 --peerport 51413 --rpc-bind-address 127.0.0.1 \
    --no-portmap --no-dht --no-lpd --no-utp
/bin/rm -rf "$tmp_config"

ms_lock_component transmission "$VERSION" "transmission/$VERSION" \
    "$TRANSMISSION_URL" "$(ms_sha256 "$transmission_archive")" archive
ms_lock_add_artifact transmission "$OPENSSL_URL" "$(ms_sha256 "$openssl_archive")" archive
ms_lock_add_artifact transmission "$LIBEVENT_URL" "$(ms_sha256 "$libevent_archive")" archive
ms_lock_add_artifact transmission "$CURL_URL" "$(ms_sha256 "$curl_archive")" archive
ms_lock_add_artifact transmission "$DMG_URL" "$(ms_sha256 "$dmg_archive")" archive

ms_log "done"
