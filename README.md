# Медиа-сервер

Нативное приложение для macOS на Apple Silicon, которое разворачивает и
обслуживает домашний медиасервер без Homebrew, Docker, Python, Node.js, Java
и ручной настройки компонентов.

## Что внутри

| Компонент | Версия | Назначение |
|---|---|---|
| Jellyfin | 12.4 | Медиасервер и веб-интерфейс |
| Sonarr | 4.0.20.3014 | Сериалы |
| Radarr | 7.0.3.10918 | Фильмы |
| Prowlarr | 3.1.0.5799 | Индексеры |
| Transmission | 4.1.4 | Загрузки |
| Bazarr | 1.6.2 | Субтитры |
| Seerr | 3.5.2 | Запросы фильмов и сериалов |
| Cloudflare Solver | 3.1.1 | Обход Cloudflare для Prowlarr |

Приложение скачивает и запускает компоненты, создаёт каталоги, генерирует
API-ключи и пароли, связывает сервисы между собой и показывает состояние
каждого из них. Секреты хранятся в связке ключей, изменяемые данные — вне
подписанного бандла.

## Требования

- macOS 14 или новее, Apple Silicon.
- Для сборки: Xcode 16+, CMake, `pkg-config`, Perl и стандартные инструменты
  командной строки. Homebrew для сборки не обязателен.
- Для запуска собранного приложения сторонние инструменты не нужны.

## Сборка

```sh
Scripts/vendor-all.sh     # скачать и собрать компоненты в Vendor/
Scripts/verify-vendor.sh  # проверить архитектуру, зависимости и контролируемые суммы
Scripts/release.sh        # собрать .app и .dmg в build/release/
```

`Scripts/release.sh` выполняет сборку, проверку бандла, подпись, нотаризацию
и упаковку DMG. Для локальной проверки без сертификата:

```sh
MS_SIGN_ADHOC=1 MS_SKIP_NOTARIZE=1 Scripts/release.sh
```

Такой DMG запускается только после снятия карантина и подтверждения
«Открыть всё равно». Публичный релиз требует Developer ID Application,
нотаризации и застапленного DMG.

## Запуск из исходников

```sh
xcodebuild -project MediaStackServer.xcodeproj \
  -scheme MediaStackServer -configuration Release \
  -derivedDataPath build/DerivedData build

open build/DerivedData/Build/Products/Release/MediaStackServer.app
```

Тесты пакета:

```sh
cd Packages/MediaStackKit && swift test
```

## Данные и логи

- Настройки и состояние: `~/Library/Application Support/Медиа-сервер/`
- Логи: `~/Library/Logs/Медиа-сервер/`
- Кэш: `~/Library/Caches/Медиа-сервер/`

Jellyfin и Transmission создаются с автоматическими паролями. Посмотреть и
скопировать их можно в «Настройки → Доступ к веб-интерфейсам».

## Обновления

Приложение использует Sparkle 2. Для реального фида нужны EdDSA-ключи, URL
appcast и хостинг; они передаются в `Scripts/release.sh` через
`MS_APPCAST_URL` и `MS_UPDATE_PUBLIC_KEY`. Обновления компонентов используют
отдельный подписанный манифест (`MS_COMPONENTS_FEED_URL`).

## Ограничения

- Прокси для Cloudflare Solver пока не настраивается из приложения.
- Для сквозной проверки загрузки нужен легальный источник торрентов и
  настроенный индексер.
- Без Developer ID и нотаризации сборка предназначена только для локальной
  приёмки.

## Лицензии

Сторонние компоненты и их лицензии перечислены в `Resources/NOTICE`.
