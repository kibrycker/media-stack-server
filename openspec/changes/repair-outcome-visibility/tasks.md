# Tasks: repair-outcome-visibility

## 1. Исход починки в UI

- [x] 1.1 Добавить в `AppModel` хранилище `repairNotes` и заполнять его в `noteRepair(outcomes:links:)` — проверка: `.failed`/`.skipped` сохраняются, `.completed` снимает заметку
- [x] 1.2 Пустой список исходов превращать в `.failed(step: "repair", ...)` с новым ключом локализации `repairUnavailable` — проверка: нажатие без движка даёт сообщение, а не молчание
- [x] 1.3 Снимать заметки у связей, ставших `.ok`, после перепроверки (`dropRepairNotesForHealthyLinks`) — проверка: зелёная связь не показывает старую ошибку
- [x] 1.4 Показывать заметку в `IntegrationRow` через существующий `ProvisioningOutcomeLine` — проверка: Debug-сборка успешна

## 2. Причина в сообщении проверки

- [x] 2.1 В `checkJellyfinLibraries` при отсутствии ключа читать пароль администратора и выбирать сообщение — проверка: `testCheckSaysRepairCanRecreateTheKeyWhenThePasswordIsKnown`, `testCheckNamesTheMissingAdminPasswordWhenTheKeyCannotBeRecreated`

## 3. Проверка

- [x] 3.1 Добавить два теста на варианты сообщения — проверка: `JellyfinLibraryTests` — 10 тестов, 0 падений
- [x] 3.2 Прогнать `swift test` — проверка: 129 тестов, 0 падений
- [x] 3.3 Прогнать `openspec validate repair-outcome-visibility --strict` — проверка: change валиден
- [ ] 3.4 Проверить на втором Mac: «Починить» показывает шаг и текст ошибки вместо повторения симптома — проверка: под сообщением связи виден исход починки
- [ ] 3.5 Проверить на втором Mac текст об отсутствии ключа: назван ли реальный блокиратор (пароль администратора) — проверка: сообщение называет секрет, которого не хватает
