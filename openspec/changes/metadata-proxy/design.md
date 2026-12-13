# Design: metadata-proxy

## Context

Прокси уже хранится в `ProxySettings` (`enabled`, `server`, `username`), пароль — в
Keychain (`provisioning.solver.proxyPassword`). `SolverProxyEnvironment` превращает это в
`PROXY_SERVER`, `PROXY_USERNAME`, `PROXY_PASSWORD` для Solver. Jellyfin и Radarr — .NET
приложения; `HttpClient` в .NET на macOS читает стандартные переменные
`HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY`/`NO_PROXY`.

Проверка на локальном Radarr: без прокси запрос к RadarrAPI/TMDb завершается ошибкой,
с `HTTPS_PROXY` поиск фильма возвращает `200` и список результатов. Jellyfin использует
тот же `HttpClient`, поэтому получает прокси тем же способом.

## Goals / Non-Goals

**Goals**
- Один переключатель, использующий уже настроенный прокси.
- Прокси только для Jellyfin и Radarr.
- Отсутствие изменений при выключенном переключателе.
- Пароль остаётся в Keychain.

**Non-Goals**
- Прокси для остальных компонентов.
- Настройка прокси в веб-интерфейсах Jellyfin/Seerr.
- Изменение DNS, `/etc/hosts` или системных сетевых настроек.

## Architecture

### Модель и миграция

```swift
struct ProxySettings: Codable, Sendable, Equatable {
    var enabled: Bool
    var server: String
    var username: String
    var useForMetadata: Bool   // новое, по умолчанию false
}
```

`AppSettings.currentSchemaVersion` повышается до 6. Миграция v5 → v6 добавляет
`"useForMetadata": false` в существующую секцию `proxy`, не меняя остальные значения.
Пароль в модели отсутствует, как и раньше.

### Построение окружения

В `SolverProxy.swift` появляется общая функция:

```swift
enum ProxyEnvironment {
    static func metadata(proxy: ProxySettings, password: String?) -> [String: String]
}
```

Правила:

1. Если `proxy.enabled == false` или `useForMetadata == false` — пустой словарь.
2. Адрес берётся из `proxy.server`; логин и пароль percent-кодируются и вставляются в
   `http://user:pass@host:port`.
3. Возвращаются `HTTPS_PROXY`, `HTTP_PROXY`, `ALL_PROXY` и
   `NO_PROXY=127.0.0.1,localhost,::1`.
4. Значения не логируются; диагностика маскирует пароль существующим механизмом.

### Применение к процессам

`ApplicationRuntime.build` формирует `componentEnvironment`:

```swift
var componentEnvironment: [ComponentID: [String: String]] = [:]
componentEnvironment[ComponentID("solver")] = solverEnvironment
let metadata = ProxyEnvironment.metadata(proxy: settings.proxy, password: password)
componentEnvironment[ComponentID("jellyfin")] = metadata
componentEnvironment[ComponentID("radarr")] = metadata
```

Пустой словарь не добавляется, чтобы не переопределять окружение без необходимости.
`ProcessSupervisor` уже поддерживает `updateComponentEnvironment` и перезапуск.

### Применение изменений

`ApplicationRuntime.apply(settings:)`:

- `proxyChanged` вычисляется как раньше.
- `metadataChanged` — изменился `useForMetadata` или параметры прокси при включённом
  переключателе.
- При `metadataChanged` обновляется окружение Jellyfin и Radarr; запущенные процессы
  перезапускаются, остановленные остаются остановленными.
- При изменении только общих параметров прокси Solver перезапускается, как раньше.
- Пароль прокси сохраняется/удаляется в Keychain до записи настроек; при ошибке
  восстанавливается прежнее значение.

### Интерфейс

В секции прокси после полей ввода появляется `Toggle`:

- RU: «Использовать для метаданных Jellyfin и Radarr»
- EN: «Use for Jellyfin and Radarr metadata»

Подсказка объясняет, что через прокси пойдут запросы к TMDb и загрузка постеров, поэтому
расходуется трафик прокси. Переключатель неактивен, если общий прокси выключен.

## Risks

- Прокси может не поддерживать CONNECT для нужных хостов; тогда Jellyfin и Radarr
  покажут сетевую ошибку, а приложение — понятное сообщение в логах компонента.
- Постеры занимают больше трафика, чем JSON метаданных. Пользователь включает это явно.
- .NET читает переменные окружения при создании первого `HttpClient`; поэтому изменение
  требует перезапуска процесса, а не только обновления окружения.
