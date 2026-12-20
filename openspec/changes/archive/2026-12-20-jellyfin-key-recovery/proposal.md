# Proposal: jellyfin-key-recovery

## Why

После пересоздания базы Jellyfin (или удаления ключа в веб-интерфейсе) в Keychain остаётся
синтаксически корректный, но уже недействительный `provisioning.jellyfin.apiKey`. Шаг
`jellyfin.libraries` получает `HTTP 401`, а шаг `jellyfin.api-key` считается выполненным и
повторно не запускается. В результате библиотеки не создаются, а человек видит ошибку
`jellyfin.libraries: HTTP 401` и не может исправить её кнопкой «Исправить»: она повторяет
только шаг библиотек с тем же ключом.

## What Changes

- Перед использованием сохранённого ключа Jellyfin приложение проверяет его запросом к
  защищённому `/System/Info`.
- Если сервер отвечает `401` или `403`, ключ пересоздаётся через сессию администратора
  (`/Users/AuthenticateByName` и `/Auth/Keys`), сохраняется в Keychain и используется дальше.
- Шаг `jellyfin.libraries` сам восстанавливает отклонённый ключ и повторяет настройку
  библиотек один раз, поэтому кнопка «Исправить» работает даже со старым журналом, где
  `jellyfin.api-key` уже отмечен выполненным.
- Сетевые ошибки и ответы `5xx` не приводят к пересозданию ключа: они возвращаются как
  ошибка, и следующий запуск повторяет проверку.
- Если ключ действителен, новый не создаётся и дубликаты в Jellyfin не появляются.

**BREAKING**: нет — меняется только поведение восстановления; формат Keychain и журнала
провижининга не меняется.

## Capabilities

### New Capabilities

Нет.

### Modified Capabilities

- `component-provisioning` — добавляется требование восстанавливать отклонённый API-ключ
  Jellyfin без ручного вмешательства.

## Impact

- **Код**: `Packages/MediaStackKit/Sources/MediaStackKit/Provisioning/JellyfinClient.swift`
  (проверка ключа), `Provisioning/ProvisioningPlan.swift` (пересоздание ключа в шагах
  `jellyfin.api-key` и `jellyfin.libraries`).
- **Тесты**: `Packages/MediaStackKit/Tests/MediaStackKitTests/ProvisioningTests.swift`,
  вспомогательный `StubHTTPServer.swift`.
- **Пользовательские данные**: обновляется только значение
  `provisioning.jellyfin.apiKey` в Keychain; настройки и медиафайлы не затрагиваются.
