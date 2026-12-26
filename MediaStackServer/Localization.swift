import Foundation
import Observation

/// Все строки, видимые пользователю. Хранение ключей в одном месте делает
/// переключение RU/EN полным и не даёт закреплённым текстам попасть в представления.
enum L10nKey: String, CaseIterable {
    case appName
    case appSubtitle

    case sidebarOverview
    case sidebarComponents
    case sidebarIntegrations
    case sidebarUpdates
    case sidebarLogs
    case sidebarSettings

    case actionStart
    case actionStop
    case actionRestart
    case actionOpen
    case actionRetry
    case actionCancel
    case actionSave
    case actionApply
    case actionCheck
    case actionRepair
    case actionRepairAll
    case actionRefresh
    case actionContinue
    case actionBack
    case actionDone
    case actionClose
    case actionExportDiagnostics
    case actionCreateBackup
    case actionRestore
    case actionShowLog
    case actionInstall
    case actionOpenPage
    case actionManualChallenge
    case actionStartAll
    case actionStopAll
    case actionAddDirectory

    case stateDisabled
    case stateStopped
    case stateStarting
    case stateRunning
    case stateStopping
    case stateCrashed
    case stateUnavailable
    case stateUnknown

    case overviewTitle
    case overviewRunningCount
    case overviewAllGood
    case overviewNeedsAttention
    case overviewQuickActions
    case overviewIntegrations
    case overviewNoProblems
    case overviewProblems

    case componentsTitle
    case componentsPort
    case componentsVersion
    case componentsLastError
    case componentsNoError
    case componentsEmpty
    case actionResetData
    case componentsResetNeedsStop
    case componentsResetConfirmTitle
    case componentsResetConfirmMessage
    case componentsResetDone

    case settingsTitle
    case settingsGeneral
    case settingsMediaDirectories
    case settingsDownloadDirectory
    case settingsPorts
    case settingsPort
    case settingsAutoStart
    case settingsNetwork
    case settingsAllowLAN
    case settingsLANComponents
    case settingsLANHint
    case settingsLogging
    case settingsLogLevel
    case settingsLogLevelHint
    case settingsMaxFileSize
    case settingsMaxFiles
    case settingsRedact
    case settingsUpdates
    case settingsCheckAutomatically
    case settingsChannel
    case settingsStable
    case settingsBeta
    case settingsAutoUpdateComponents
    case settingsLanguage
    case settingsRestartWarning
    case settingsRestartConfirm
    case settingsPortConflict
    case settingsRemove
    case settingsCredentials
    case settingsCredentialsHint
    case settingsJellyfinPassword
    case settingsJellyfinPasswordPlaceholder
    case settingsJellyfinPasswordSaved
    case settingsJellyfinPasswordHint
    case settingsUsername
    case settingsShowPassword
    case settingsHidePassword
    case settingsCopyPassword
    case settingsPasswordCopied
    case settingsSolverProxy
    case settingsProxyEnabled
    case settingsProxyServer
    case settingsProxyUsername
    case settingsProxyPassword
    case settingsProxyPasswordPlaceholder
    case settingsProxyPasswordSaved
    case settingsProxyRemovePassword
    case settingsProxyClearPending
    case settingsProxyMetadata
    case settingsProxyBypass
    case settingsProxyHint
    case settingsBrowser
    case settingsBrowserDefault
    case settingsBrowserHint
    case settingsBrowserMissing
    case settingsStartComponentsAtLaunch
    case settingsStartComponentsAtLaunchHint
    case settingsLaunchAtLogin
    case settingsLaunchAtLoginHint
    case loginItemStatusEnabled
    case loginItemStatusNotRegistered
    case loginItemStatusRequiresApproval
    case loginItemStatusNotFound
    case loginItemStatusError
    case loginItemOpenSystemSettings
    case loginItemInstallHint
    case menuBarOpenWindow
    case menuBarQuit
    case menuBarStatusStarting
    case menuBarStatusAllRunning
    case menuBarStatusSomeStopped
    case menuBarStatusProblems
    case settingsInterfaceMode
    case settingsInterfaceModeDock
    case settingsInterfaceModeMenuBar
    case settingsInterfaceModeHint

    case onboardingTitle
    case onboardingWelcomeTitle
    case onboardingWelcomeBody
    case onboardingCompatibilityTitle
    case onboardingSupported
    case onboardingUnsupported
    case onboardingDirectoriesTitle
    case onboardingDirectoriesBody
    case onboardingPortsTitle
    case onboardingPortsBody
    case onboardingStartTitle
    case onboardingStartBody
    case onboardingSkip
    case onboardingFinish

    case integrationsTitle
    case integrationsCheckAll
    case integrationsOk
    case integrationsBroken
    case integrationsUnknown
    case integrationsEmpty
    case integrationsSolverManual
    case repairUnavailable

    case updatesTitle
    case updatesApp
    case updatesComponents
    case updatesBackups
    case updatesJournal
    case updatesCheck
    case updatesNoUpdates
    case updatesAvailable
    case updatesInstall
    case updatesBlocked
    case updatesRequires
    case updatesEmptyFeed
    case updatesBackupNow
    case updatesRestoreConfirm
    case updatesNoBackups
    case updatesNoJournal
    case updatesInstalling
    case updatesMinApp
    case updatesCurrent

    case logsTitle
    case logsComponent
    case logsSearch
    case logsFollow
    case logsLevel
    case logsEmpty
    case logsChoose
    case logsLines

    case genericOptional
    case genericPid
    case genericExitCode
    case genericCopy
    case genericArchitecture
    case genericMacOS

    case catalogMissingFile
    case catalogLoadFailed
    case catalogBrokenTitle
    case catalogBrokenBody
    case catalogCheckAgain

    case menuServer
    case solverMissing

    case updatesMinimumSystem
    case updatesOpenLog
    case updatesNoticeAvailable
    case updatesNoticeApp
    case updatesAutoApplied
    case updatesAutoFailed

    case quitForcedTitle
    case quitForcedBody

    case errorTitle
    case noticeTitle
    case busyLabel

    case manualTitle
    case manualIntro
    case manualURL
    case manualLoad
    case manualSolved
    case manualWaiting
    case manualSubmit
    case manualCookieCount
}

@MainActor
@Observable
final class Localization {
    enum Language: String, CaseIterable, Identifiable {
        case ru
        case en

        var id: String { rawValue }
        var title: String {
            switch self {
            case .ru: "Русский"
            case .en: "English"
            }
        }
    }

    private static let storageKey = "MediaStackLanguage"

    var language: Language {
        didSet {
            UserDefaults.standard.set(language.rawValue, forKey: Self.storageKey)
            MSLocalization.isEnglish = language == .en
        }
    }

    init() {
        let stored = UserDefaults.standard.string(forKey: Self.storageKey)
        let language = Language(rawValue: stored ?? "") ?? .ru
        self.language = language
        MSLocalization.isEnglish = language == .en
    }

    subscript(_ key: L10nKey) -> String { text(key) }

    func text(_ key: L10nKey) -> String {
        let entry = Self.table[key] ?? (key.rawValue, key.rawValue)
        return language == .en ? entry.en : entry.ru
    }

    func format(_ key: L10nKey, _ arguments: CVarArg...) -> String {
        String(format: text(key), locale: Locale(identifier: language.rawValue), arguments: arguments)
    }

    // MARK: - Таблица

    private static let table: [L10nKey: (ru: String, en: String)] = [
        .appName: ("Медиа-сервер", "MediaStack"),
        .appSubtitle: (
            "Автономный медиасервер для Apple Silicon",
            "Self-contained media server for Apple Silicon"
        ),

        .sidebarOverview: ("Обзор", "Overview"),
        .sidebarComponents: ("Компоненты", "Components"),
        .sidebarIntegrations: ("Интеграции", "Integrations"),
        .sidebarUpdates: ("Обновления", "Updates"),
        .sidebarLogs: ("Логи", "Logs"),
        .sidebarSettings: ("Настройки", "Settings"),

        .actionStart: ("Запустить", "Start"),
        .actionStop: ("Остановить", "Stop"),
        .actionRestart: ("Перезапустить", "Restart"),
        .actionOpen: ("Открыть", "Open"),
        .actionRetry: ("Повторить", "Retry"),
        .actionCancel: ("Отмена", "Cancel"),
        .actionSave: ("Сохранить", "Save"),
        .actionApply: ("Применить", "Apply"),
        .actionCheck: ("Проверить", "Check"),
        .actionRepair: ("Починить", "Repair"),
        .actionRepairAll: ("Починить все", "Repair all"),
        .actionRefresh: ("Обновить", "Refresh"),
        .actionContinue: ("Продолжить", "Continue"),
        .actionBack: ("Назад", "Back"),
        .actionDone: ("Готово", "Done"),
        .actionClose: ("Закрыть", "Close"),
        .actionExportDiagnostics: ("Экспорт диагностики", "Export diagnostics"),
        .actionCreateBackup: ("Создать резервную копию", "Create backup"),
        .actionRestore: ("Восстановить", "Restore"),
        .actionShowLog: ("Показать лог", "Show log"),
        .actionInstall: ("Установить", "Install"),
        .actionOpenPage: ("Открыть страницу", "Open page"),
        .actionManualChallenge: ("Пройти challenge вручную", "Solve challenge manually"),
        .actionStartAll: ("Запустить всё", "Start all"),
        .actionStopAll: ("Остановить всё", "Stop all"),
        .actionAddDirectory: ("Добавить каталог", "Add folder"),

        .stateDisabled: ("Отключён", "Disabled"),
        .stateStopped: ("Остановлен", "Stopped"),
        .stateStarting: ("Запускается", "Starting"),
        .stateRunning: ("Работает", "Running"),
        .stateStopping: ("Останавливается", "Stopping"),
        .stateCrashed: ("Упал", "Crashed"),
        .stateUnavailable: ("Недоступен", "Unavailable"),
        .stateUnknown: ("Неизвестно", "Unknown"),

        .overviewTitle: ("Состояние медиасервера", "Media server status"),
        .overviewRunningCount: ("Работают %d из %d компонентов", "%d of %d components are running"),
        .overviewAllGood: ("Все компоненты работают", "All components are running"),
        .overviewNeedsAttention: ("Требуется внимание", "Needs attention"),
        .overviewQuickActions: ("Быстрые действия", "Quick actions"),
        .overviewIntegrations: ("Связи", "Connections"),
        .overviewNoProblems: ("Разрывов не найдено", "No broken connections"),
        .overviewProblems: ("Проблемных связей: %d", "Broken connections: %d"),

        .componentsTitle: ("Компоненты", "Components"),
        .componentsPort: ("Порт", "Port"),
        .componentsVersion: ("Версия", "Version"),
        .componentsLastError: ("Последняя ошибка", "Last error"),
        .componentsNoError: ("Ошибок нет", "No errors"),
        .componentsEmpty: ("В каталоге нет компонентов", "The catalog has no components"),
        .actionResetData: ("Сбросить данные", "Reset data"),
        .componentsResetNeedsStop: (
            "Чтобы сбросить данные, сначала остановите компонент",
            "Stop the component before resetting its data"
        ),
        .componentsResetConfirmTitle: ("Сбросить данные «%@»?", "Reset data of “%@”?"),
        .componentsResetConfirmMessage: (
            "База, настройки и пользователи Jellyfin будут удалены безвозвратно. Медиатека и каталог загрузок не пострадают. Следующий запуск настроит компонент заново.",
            "Jellyfin's database, settings and users will be permanently deleted. The media library and downloads are unaffected. The next start will set the component up again."
        ),
        .componentsResetDone: (
            "Данные компонента сброшены",
            "Component data has been reset"
        ),

        .settingsTitle: ("Настройки", "Settings"),
        .settingsGeneral: ("Общие", "General"),
        .settingsMediaDirectories: ("Каталоги медиатеки", "Media folders"),
        .settingsDownloadDirectory: ("Каталог загрузок", "Download folder"),
        .settingsPorts: ("Порты", "Ports"),
        .settingsPort: ("Порт", "Port"),
        .settingsAutoStart: ("Автозапуск", "Start automatically"),
        .settingsNetwork: ("Сеть", "Network"),
        .settingsAllowLAN: ("Доступ из локальной сети", "Allow access from the local network"),
        .settingsLANComponents: ("Компоненты в локальной сети", "Components on the local network"),
        .settingsLANHint: (
            "Компоненты становятся доступны другим устройствам только после явного выбора. "
                + "Solver остаётся доступен только на этом Mac.",
            "Components become reachable from other devices only after you select them. "
                + "The solver remains available only on this Mac."
        ),
        .settingsLogging: ("Логирование", "Logging"),
        .settingsLogLevel: ("Уровень логов", "Log level"),
        .settingsLogLevelHint: (
            "WARNING скрывает INFO и DEBUG в разделе «Логи». "
                + "Записи не удаляются: их можно показать фильтрами по уровню.",
            "WARNING hides INFO and DEBUG in the Logs section. "
                + "Records are kept and can be revealed with the level filters."
        ),
        .settingsMaxFileSize: ("Максимальный размер файла, КБ", "Maximum file size, KB"),
        .settingsMaxFiles: ("Количество файлов", "Number of files"),
        .settingsRedact: ("Скрывать секреты в логах", "Redact secrets in logs"),
        .settingsUpdates: ("Обновления", "Updates"),
        .settingsCheckAutomatically: ("Проверять автоматически", "Check automatically"),
        .settingsChannel: ("Канал обновлений", "Update channel"),
        .settingsStable: ("Стабильный", "Stable"),
        .settingsBeta: ("Бета", "Beta"),
        .settingsAutoUpdateComponents: ("Обновлять автоматически", "Update automatically"),
        .settingsLanguage: ("Язык интерфейса", "Interface language"),
        .settingsRestartWarning: (
            "Изменения портов или автозапуска потребуют перезапуска затронутых компонентов.",
            "Changing ports or auto-start requires restarting the affected components."
        ),
        .settingsRestartConfirm: (
            "Перезапустить компоненты сейчас?",
            "Restart the affected components now?"
        ),
        .settingsPortConflict: ("Порт уже занят", "Port is already in use"),
        .settingsRemove: ("Удалить", "Remove"),
        .settingsCredentials: ("Доступ к веб-интерфейсам", "Web interface access"),
        .settingsCredentialsHint: (
            "Пароли созданы автоматически и хранятся в связке ключей. "
                + "Они нужны при входе в Jellyfin, Radarr, Sonarr, Prowlarr, "
                + "Transmission или Bazarr. Пароль Jellyfin, заданный вручную, "
                + "можно ввести в поле выше.",
            "Passwords were generated automatically and are stored in the Keychain. "
                + "They are needed to sign in to Jellyfin, Radarr, Sonarr, Prowlarr, "
                + "Transmission or Bazarr. A Jellyfin password you set yourself can "
                + "be entered in the field above."
        ),
        .settingsJellyfinPassword: ("Пароль администратора Jellyfin", "Jellyfin admin password"),
        .settingsJellyfinPasswordPlaceholder: ("пароль от Jellyfin", "Jellyfin password"),
        .settingsJellyfinPasswordSaved: ("Сохранён в Keychain", "Saved in Keychain"),
        .settingsJellyfinPasswordHint: (
            "Нужен, если пароля нет в связке ключей или он не подходит — например, "
                + "данные Jellyfin перенесены с другого Mac. Введите актуальный пароль "
                + "и нажмите «Сохранить»: приложение заменит сохранённый, создаст "
                + "API-ключ Jellyfin и восстановит связи.",
            "Needed when the password is missing from the Keychain or does not "
                + "match — for example, Jellyfin data was copied from another Mac. "
                + "Enter the current password and press Save: the app will replace "
                + "the stored one, create the Jellyfin API key and repair the links."
        ),
        .settingsUsername: ("Пользователь", "Username"),
        .settingsShowPassword: ("Показать пароль", "Show password"),
        .settingsHidePassword: ("Скрыть пароль", "Hide password"),
        .settingsCopyPassword: ("Скопировать пароль", "Copy password"),
        .settingsPasswordCopied: ("Пароль скопирован", "Password copied"),
        .settingsSolverProxy: ("Прокси для Solver", "Solver proxy"),
        .settingsProxyEnabled: ("Использовать прокси", "Use a proxy"),
        .settingsProxyServer: ("Адрес и порт", "Address and port"),
        .settingsProxyUsername: ("Имя пользователя", "Username"),
        .settingsProxyPassword: ("Пароль", "Password"),
        .settingsProxyPasswordPlaceholder: (
            "Оставьте пустым, чтобы не менять",
            "Leave empty to keep the current password"
        ),
        .settingsProxyPasswordSaved: ("Пароль сохранён", "Password saved"),
        .settingsProxyRemovePassword: ("Удалить пароль", "Remove password"),
        .settingsProxyClearPending: (
            "Пароль будет удалён при применении.",
            "The password will be removed when you apply the settings."
        ),
        .settingsProxyMetadata: (
            "Прокси для метаданных (компоненты)",
            "Proxy for metadata (components)"
        ),
        .settingsProxyBypass: (
            "Обход прокси: свои адреса",
            "Bypass the proxy: extra hosts"
        ),
        .settingsProxyHint: (
            "Прокси используется браузерным движком Solver. Отметьте компоненты, "
                + "которым нужен доступ к TMDb и TVDB через этот прокси: их запросы "
                + "метаданных и загрузка постеров пойдут через него и расходуют трафик. "
                + "Локальные адреса (loopback и домашняя сеть) исключены из прокси; "
                + "дополнительные хосты и подсети можно указать в поле «Обход прокси». "
                + "После изменения затронутые компоненты перезапускаются.",
            "The proxy is used by the solver browser engine. Select the components "
                + "that need TMDb and TVDB access through it: their metadata requests "
                + "and poster downloads go through the proxy and consume its traffic. "
                + "Local addresses (loopback and the home network) bypass the proxy; "
                + "extra hosts and subnets can be added in the bypass field. "
                + "Affected components restart after a change."
        ),
        .settingsBrowser: ("Браузер для веб-интерфейсов", "Browser for web interfaces"),
        .settingsBrowserDefault: (
            "Системный браузер по умолчанию",
            "System default browser"
        ),
        .settingsBrowserHint: (
            "Выбор применяется ко всем компонентам и не требует перезапуска.",
            "The choice applies to every component and does not require a restart."
        ),
        .settingsBrowserMissing: (
            "Выбранный браузер недоступен. Адрес открыт в системном браузере; "
                + "выберите браузер заново в настройках.",
            "The selected browser is unavailable. The address was opened in the system "
                + "browser; choose a browser again in Settings."
        ),
        .settingsStartComponentsAtLaunch: (
            "Автозапуск компонентов при запуске приложения",
            "Start components when the app opens"
        ),
        .settingsStartComponentsAtLaunchHint: (
            "Действует при следующем запуске приложения: стартуют компоненты, "
                + "отмеченные в разделе «Порты». Само приложение при этом открывается, "
                + "как обычно.",
            "Applies the next time the app opens: the components ticked in the "
                + "Ports section start. The app itself opens as usual."
        ),
        .settingsLaunchAtLogin: ("Запускать при входе в систему", "Start at login"),
        .settingsLaunchAtLoginHint: (
            "Приложение запускается после входа в систему и поднимает компоненты "
                + "само. Без приложения серверы не работают.",
            "The app starts after you log in and brings the components up itself. "
                + "The servers do not run without the app."
        ),
        .loginItemStatusEnabled: ("Зарегистрирован в списке входа", "Registered as a login item"),
        .loginItemStatusNotRegistered: ("Не зарегистрирован", "Not registered"),
        .loginItemStatusRequiresApproval: (
            "Система ждёт разрешения в Системных настройках",
            "Waiting for approval in System Settings"
        ),
        .loginItemStatusNotFound: (
            "Не найден: приложение не установлено в «Приложения»",
            "Not found: the app is not installed in Applications"
        ),
        .loginItemStatusError: ("Не удалось зарегистрировать: %@", "Could not register: %@"),
        .loginItemOpenSystemSettings: (
            "Открыть настройки входа",
            "Open Login Items settings"
        ),
        .loginItemInstallHint: (
            "Надёжная регистрация работает, когда приложение установлено "
                + "из дистрибутива в «Приложения».",
            "Registration is reliable when the app is installed from the "
                + "installer into Applications."
        ),
        .menuBarOpenWindow: ("Открыть окно", "Open window"),
        .menuBarQuit: ("Завершить", "Quit"),
        .menuBarStatusStarting: ("Запуск или остановка серверов…", "Starting or stopping servers…"),
        .menuBarStatusAllRunning: ("Все серверы запущены", "All servers running"),
        .menuBarStatusSomeStopped: ("Не все серверы запущены", "Not all servers running"),
        .menuBarStatusProblems: ("Есть проблемы с компонентами", "Some components have problems"),
        .settingsInterfaceMode: ("Режим приложения", "App mode"),
        .settingsInterfaceModeDock: ("Dock", "Dock"),
        .settingsInterfaceModeMenuBar: ("Строка меню", "Menu bar"),
        .settingsInterfaceModeHint: (
            "В режиме строки меню иконка исчезает из Dock, а всё управление — "
                + "окно, запуск и остановка серверов — остаётся в иконке "
                + "строки меню. Переключение применяется сразу.",
            "In menu-bar mode the icon leaves the Dock and everything — the "
                + "window, starting and stopping servers — stays in the menu "
                + "bar icon. A switch applies immediately."
        ),

        .onboardingTitle: ("Первый запуск", "First run"),
        .onboardingWelcomeTitle: ("Добро пожаловать в Медиа-сервер", "Welcome to MediaStack"),
        .onboardingWelcomeBody: (
            "Приложение само скачает и запустит Jellyfin, Sonarr, Radarr, Prowlarr, "
                + "Transmission, Bazarr, Seerr и решатель Cloudflare. Ничего устанавливать отдельно не нужно.",
            "The app runs Jellyfin, Sonarr, Radarr, Prowlarr, Transmission, Bazarr, Seerr "
                + "and the Cloudflare solver by itself. Nothing else needs to be installed."
        ),
        .onboardingCompatibilityTitle: ("Проверка совместимости", "Compatibility check"),
        .onboardingSupported: ("Этот Mac поддерживается", "This Mac is supported"),
        .onboardingUnsupported: ("Mac не поддерживается", "This Mac is not supported"),
        .onboardingDirectoriesTitle: ("Каталоги", "Folders"),
        .onboardingDirectoriesBody: (
            "Выберите, где хранить медиатеку и загрузки. Приложение запомнит выбор, "
                + "даже если онбординг будет прерван.",
            "Choose where media and downloads live. The choice is kept even if onboarding "
                + "is interrupted."
        ),
        .onboardingPortsTitle: ("Порты", "Ports"),
        .onboardingPortsBody: (
            "Порты назначены автоматически. Конфликты подсвечены, их можно изменить в настройках.",
            "Ports are assigned automatically. Conflicts are highlighted and can be changed in Settings."
        ),
        .onboardingStartTitle: ("Запуск", "Start"),
        .onboardingStartBody: (
            "Сейчас приложение запустит компоненты и настроит связи между ними.",
            "The app will now start the components and configure the connections between them."
        ),
        .onboardingSkip: ("Пропустить", "Skip"),
        .onboardingFinish: ("Завершить", "Finish"),

        .integrationsTitle: ("Интеграции", "Integrations"),
        .integrationsCheckAll: ("Проверить все связи", "Check all connections"),
        .integrationsOk: ("Работает", "Working"),
        .integrationsBroken: ("Разрыв", "Broken"),
        .integrationsUnknown: ("Нет данных", "Unknown"),
        .integrationsEmpty: ("Связи ещё не проверены", "Connections have not been checked yet"),
        .repairUnavailable: (
            "Починка недоступна: настройка компонентов не загружена, перезапустите приложение",
            "Repair unavailable: component configuration is not loaded, restart the app"
        ),
        .integrationsSolverManual: (
            "Если индексатор требует Cloudflare, решатель можно пройти вручную.",
            "If an indexer requires Cloudflare, the challenge can be solved manually."
        ),

        .updatesTitle: ("Обновления и резервные копии", "Updates and backups"),
        .updatesApp: ("Приложение", "Application"),
        .updatesComponents: ("Компоненты", "Components"),
        .updatesBackups: ("Резервные копии", "Backups"),
        .updatesJournal: ("Журнал обновлений", "Update history"),
        .updatesCheck: ("Проверить обновления", "Check for updates"),
        .updatesNoUpdates: ("Обновлений нет", "No updates available"),
        .updatesAvailable: ("Доступна версия %@", "Version %@ is available"),
        .updatesInstall: ("Установить обновление", "Install update"),
        .updatesBlocked: ("Заблокировано", "Blocked"),
        .updatesRequires: ("Требует %@", "Requires %@"),
        .updatesEmptyFeed: (
            "Канал обновлений не настроен. Укажите MSAppcastURL и MSComponentsFeedUrl в Info.plist.",
            "The update channel is not configured. Set MSAppcastURL and MSComponentsFeedUrl in Info.plist."
        ),
        .updatesBackupNow: ("Создать копию", "Create backup"),
        .updatesRestoreConfirm: (
            "Восстановить данные из этой копии? Текущие конфигурации будут заменены.",
            "Restore data from this backup? Current configurations will be replaced."
        ),
        .updatesNoBackups: ("Резервных копий пока нет", "No backups yet"),
        .updatesNoJournal: ("Журнал пуст", "The history is empty"),
        .updatesInstalling: ("Установка…", "Installing…"),
        .updatesMinApp: ("Нужна версия приложения %@", "Requires app version %@"),
        .updatesCurrent: ("Установлена версия %@", "Installed version %@"),

        .logsTitle: ("Логи", "Logs"),
        .logsComponent: ("Компонент", "Component"),
        .logsSearch: ("Поиск", "Search"),
        .logsFollow: ("Следить за новыми", "Follow new lines"),
        .logsLevel: ("Уровень", "Level"),
        .logsEmpty: ("Записей нет", "No entries"),
        .logsChoose: ("Выберите компонент", "Choose a component"),
        .logsLines: ("Строк: %d", "Lines: %d"),

        .genericOptional: ("опционально", "optional"),
        .genericPid: ("PID", "PID"),
        .genericExitCode: ("Код выхода", "Exit code"),
        .genericCopy: ("Скопировать", "Copy"),
        .genericArchitecture: ("Архитектура", "Architecture"),
        .genericMacOS: ("macOS", "macOS"),

        .catalogMissingFile: (
            "В бандле отсутствует components.lock.json",
            "The bundle has no components.lock.json"
        ),
        .catalogLoadFailed: (
            "Не удалось загрузить каталог: %@",
            "Failed to load the catalog: %@"
        ),
        .catalogBrokenTitle: ("Манифест компонентов повреждён", "The component manifest is damaged"),
        .catalogBrokenBody: (
            "Приложение не запускает серверы, пока каталог не будет исправлен.",
            "The app will not start any servers until the catalog is fixed."
        ),
        .catalogCheckAgain: ("Проверить снова", "Check again"),

        .menuServer: ("Сервер", "Server"),
        .solverMissing: ("Компонент solver не найден", "The solver component is missing"),

        .updatesMinimumSystem: ("macOS %@ или новее", "macOS %@ or newer"),
        .updatesOpenLog: ("Открыть лог", "Open log"),
        .updatesNoticeAvailable: (
            "Доступны обновления компонентов: %@",
            "Component updates are available: %@"
        ),
        .updatesNoticeApp: (
            "Доступна новая версия приложения %@",
            "A new app version %@ is available"
        ),
        .updatesAutoApplied: (
            "Автоматически обновлено: %@",
            "Updated automatically: %@"
        ),
        .updatesAutoFailed: (
            "Автоматическое обновление не удалось: %@",
            "Automatic update failed: %@"
        ),
        .quitForcedTitle: (
            "Некоторые компоненты пришлось завершить принудительно",
            "Some components had to be forced to stop"
        ),
        .quitForcedBody: (
            "По истечении дедлайна отправлен SIGKILL: %@",
            "SIGKILL was sent after the deadline: %@"
        ),

        .errorTitle: ("Ошибка", "Error"),
        .noticeTitle: ("Готово", "Done"),
        .busyLabel: ("Выполняется…", "Working…"),

        .manualTitle: ("Ручное прохождение Cloudflare", "Manual Cloudflare challenge"),
        .manualIntro: (
            "Введите адрес индексатора. Пройдите проверку в этом окне — cookies будут переданы решателю.",
            "Enter the indexer URL. Solve the challenge in this window; cookies will be passed to the solver."
        ),
        .manualURL: ("Адрес индексатора", "Indexer URL"),
        .manualLoad: ("Загрузить", "Load"),
        .manualSolved: ("Проверка пройдена", "Challenge solved"),
        .manualWaiting: ("Ожидание проверки…", "Waiting for the challenge…"),
        .manualSubmit: ("Передать cookies", "Pass cookies"),
        .manualCookieCount: ("Найдено cookies: %d", "Cookies found: %d"),
    ]
}
