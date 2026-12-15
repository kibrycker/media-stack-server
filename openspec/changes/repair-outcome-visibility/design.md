# Design: repair-outcome-visibility

## Context

Путь починки: `AppModel.repair(_:)` → `ApplicationRuntime.repair(links:)` →
`ProvisioningEngine.repair(steps:of:)` → `ProvisioningOutcome` (`.completed(executed:)`,
`.skipped(reason:)`, `.failed(step:message:)`).

До исправления `AppModel` результат выбрасывал (`_ = await runtime.repair(...)`), после
чего связь перепроверялась. Если починка упала на первом же шаге (например,
`jellyfin.wizard` с «мастер завершён, но пароль администратора отсутствует в Keychain»),
пользователь видел исходную причину проверки и заключение «починка не отработала».

Второй случай: `runtime.repair` возвращает `[:]`, когда `provisioning == nil`
(каталог не загрузился) — тоже без единого слова.

## Goals / Non-Goals

**Goals**
- Исход починки виден рядом с той связью, для которой запускался.
- Пустой результат — это сообщение, а не отсутствие реакции.
- Заметка исчезает, когда связь стала работоспособной.

**Non-Goals**
- Хранение истории попыток и журнал починок.
- Автоисправление причин, которые приложение не может устранить само.

## Architecture

### Хранение и отображение

`AppModel.repairNotes: [String: ProvisioningOutcome]` — ключ идентификатор связи
(`IntegrationLink.id`). Заполняется в `noteRepair(outcomes:links:)`:

- `outcomes.isEmpty` → для каждой связи `.failed(step: "repair", message: localization[.repairUnavailable])`;
- по итогу владельца связи: `.completed` → заметка снимается, `.skipped`/`.failed` →
  сохраняется.

`dropRepairNotesForHealthyLinks()` после перепроверки убирает заметки у связей в
состоянии `.ok`, поэтому зелёная связь не может нести старую ошибку.

`IntegrationsView` рисует заметку существующим `ProvisioningOutcomeLine` — тот же
компонент, что на вкладке компонентов, так что формулировки шага и ошибки совпадают в
обеих местах.

### Сообщение проверки

`checkJellyfinLibraries` при отсутствии ключа дополнительно читает
`provisioning.jellyfin.adminPassword`:

- пароль есть → ключ восстановим: «API-ключ Jellyfin отсутствует — нажмите „Починить“…»;
- пароля нет → «…и пароль администратора не найден в Keychain — приложение не может
  создать ключ»: это и есть настоящий блокиратор, который раньше не показывался.

Обе ветки — `MSLocalization.text`, поэтому поведение тестов детерминировано
(`isEnglish = false` по умолчанию).

## Risks

- Длинные сообщения об ошибке могут растягивать строку связи — текст мелкий
  (`.caption`) и выделен `textSelection`, так что остаётся читаемым.
- Заметка живёт до следующей проверки: если пользователь перезапустил приложение,
  она исчезает вместе с состоянием UI — это осознанно, история не нужна.

## Testing

`JellyfinLibraryTests`:

- `testCheckSaysRepairCanRecreateTheKeyWhenThePasswordIsKnown` — пароль есть → сообщение
  содержит «Починить» и не содержит «не найден»;
- `testCheckNamesTheMissingAdminPasswordWhenTheKeyCannotBeRecreated` — пароля нет →
  сообщение называет «пароль администратора».

Полный прогон `swift test` в `Packages/MediaStackKit` и Debug-сборка приложения.
