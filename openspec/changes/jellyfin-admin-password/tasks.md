# Tasks: jellyfin-admin-password

## 1. Поле пароля в настройках

- [x] 1.1 Добавить `AppModel.jellyfinAdminPasswordDraft` и `hasJellyfinAdminPassword` — проверка: поле не попадает в `settingsDraft`
- [x] 1.2 SecureField «Пароль администратора Jellyfin» в секции «Доступ к веб-интерфейсам» с меткой «Сохранён в Keychain» — проверка: Debug-сборка успешна
- [x] 1.3 Ключи локализации `settingsJellyfinPassword`, `…Placeholder`, `…Saved`, `…Hint` (RU/EN) и уточнённая подсказка секции — проверка: обе языковые таблицы полны

## 2. Сохранение и автопочинка

- [x] 2.1 Параметр `jellyfinAdminPassword` в `ApplicationRuntime.apply`, запись в Keychain до сохранения настроек — проверка: пароль не пишется в `settings.json`
- [x] 2.2 После успешного сохранения с введённым паролем — `repairJellyfinAfterPassword()` (ссылки с owner `jellyfin` → `runtime.repair` → перепроверка, снятие заметок у `.ok`) — проверка: ключ создаётся без отдельного нажатия «Починить»
- [x] 2.3 Сообщение проверки без пароля ссылается на поле в настройках — проверка: `testCheckNamesTheMissingAdminPasswordWhenTheKeyCannotBeRecreated` проходит
- [x] 2.4 Ответ Jellyfin 401 на вход по сохранённому паролю превращается в `ProvisioningStepError` с текстом про несовпадение пароля и поле в настройках — проверка: `testApiKeyStepExplainsThatTheStoredPasswordDoesNotMatch` проходит
- [x] 2.5 Подсказка поля и сообщение проверки покрывают случай «пароль в Keychain есть, но не подходит» (данные перенесены с другого Mac) — проверка: Debug-сборка успешна

## 3. Проверка

- [x] 3.1 Прогнать `swift test` — проверка: 130 тестов, 0 падений
- [x] 3.2 Прогнать `openspec validate jellyfin-admin-password --strict` — проверка: change валиден
- [ ] 3.3 Проверить на Mac без пароля в Keychain: ввод пароля → в Jellyfin появляется ключ `MediaStack`, связь «Библиотеки Jellyfin» зелёная — проверка: связь проходит без ручной починки
- [ ] 3.4 Проверить неверный пароль: под связью виден шаг и текст ошибки, повторное «Починить» пробует снова — проверка: причина видна, а не исходный симптом
- [ ] 3.5 Проверить, что `settings.json` не содержит пароль — проверка: grep по файлу пуст
