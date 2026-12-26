import Foundation

/// Строит упорядоченные идемпотентные шаги провижининга для каждого
/// компонента.
///
/// Шаги — это замыкания, а не классы, поэтому план остаётся значением,
/// которое можно создать из текущих настроек. Ledger решает, какие уже
/// выполнялись; каждый шаг всё равно написан так, чтобы сходиться при
/// повторном выполнении.
struct ProvisioningPlan: Sendable {
    let preparation: ComponentPreparation

    init(preparation: ComponentPreparation) {
        self.preparation = preparation
    }

    func steps() -> [ComponentID: [ProvisioningStep]] {
        [
            ComponentID("jellyfin"): jellyfinSteps(),
            ComponentID("sonarr"): sonarrSteps(),
            ComponentID("radarr"): radarrSteps(),
            ComponentID("transmission"): transmissionSteps(),
            ComponentID("prowlarr"): prowlarrSteps(),
            ComponentID("bazarr"): bazarrSteps(),
            ComponentID("seerr"): seerrSteps(),
        ]
    }

    // MARK: - Jellyfin

    private func jellyfinSteps() -> [ProvisioningStep] {
        let preparation = self.preparation

        let wizard = ProvisioningStep(id: "jellyfin.wizard") { _ in
            let client = JellyfinClient(port: preparation.port(for: ComponentID("jellyfin")))
            let info = try await client.publicInfo()
            if info["startupWizardCompleted"]?.boolValue == true {
                guard try preparation.secrets.value(
                    ProvisioningSecretKey.jellyfinAdminPassword
                ) != nil else {
                    throw ProvisioningStepError(
                        message: MSLocalization.text(
                            "Мастер Jellyfin уже завершён, но пароль администратора "
                                + "отсутствует в Keychain. Сбросьте пароль в Jellyfin вручную.",
                            "The Jellyfin wizard is already complete, but the admin "
                                + "password is missing from the Keychain. Reset it in Jellyfin."
                        )
                    )
                }
                return
            }
            let password = try preparation.secrets.ensure(
                ProvisioningSecretKey.jellyfinAdminPassword,
                kind: .password
            )
            try await client.ensureWizard(adminName: ProvisioningAccount.jellyfinUsername, password: password)
        }

        let apiKey = ProvisioningStep(id: "jellyfin.api-key") { _ in
            let client = JellyfinClient(port: preparation.port(for: ComponentID("jellyfin")))
            _ = try await jellyfinAPIKey(client: client, preparation: preparation)
        }

        let libraries = ProvisioningStep(id: "jellyfin.libraries") { context in
            let paths = ProvisioningPaths(settings: context.settings, layout: context.layout)
            try paths.createDirectories()
            let client = JellyfinClient(port: preparation.port(for: ComponentID("jellyfin")))
            let key = try await jellyfinAPIKey(client: client, preparation: preparation)
            do {
                try await ensureJellyfinLibraries(client: client, key: key, paths: paths)
            } catch let error as HTTPError where error.isUnauthorized {
                // В более старых ledger `jellyfin.api-key` уже отмечен как
                // выполненный, поэтому токен, который сервер больше не знает,
                // не может быть заменён этим шагом. Пересоздаём его здесь и
                // повторяем попытку один раз.
                let refreshed = try await jellyfinAPIKey(
                    client: client,
                    preparation: preparation,
                    forceRefresh: true
                )
                try await ensureJellyfinLibraries(
                    client: client,
                    key: refreshed,
                    paths: paths
                )
            }
        }

        return [wizard, apiKey, libraries]
    }

    /// Возвращает API-ключ Jellyfin, который принимает запущенный сервер.
    ///
    /// Значению в Keychain не доверяют вечно: пересозданная база или
    /// удалённый ключ оставляют его синтаксически валидным, но отклоняемым
    /// с `401`. Если проверка не проходит, ключ пересоздаётся через сеанс
    /// администратора вместо молчаливого переиспользования.
    private func jellyfinAPIKey(
        client: JellyfinClient,
        preparation: ComponentPreparation,
        forceRefresh: Bool = false
    ) async throws -> String {
        if !forceRefresh,
           let stored = try preparation.secrets.value(ProvisioningSecretKey.jellyfinAPIKey),
           !stored.isEmpty,
           try await client.isAPIKeyValid(stored) {
            return stored
        }
        guard let password = try preparation.secrets.value(
            ProvisioningSecretKey.jellyfinAdminPassword
        ) else {
            throw ProvisioningStepError(message: MSLocalization.text(
                "Пароль администратора Jellyfin не найден",
                "Jellyfin admin password was not found"
            ))
        }
        let token: String
        do {
            token = try await client.authenticate(
                username: ProvisioningAccount.jellyfinUsername,
                password: password
            )
        } catch let error as HTTPError where error.isUnauthorized {
            // Сохранённый пароль просто не тот, что знает сервер: данные
            // Jellyfin пришли с другого Mac, а Keychain — нет, или пароль
            // меняли в веб-интерфейсе. Оставленный как голый `401`, он
            // читается как сломанный сервер, а не как неверный пароль.
            throw ProvisioningStepError(message: MSLocalization.text(
                "Пароль администратора Jellyfin не подходит: Jellyfin отклонил вход "
                    + "(HTTP 401). Введите актуальный пароль в настройках "
                    + "(«Доступ к веб-интерфейсам») и сохраните — приложение "
                    + "заменит сохранённый пароль и создаст API-ключ.",
                "The Jellyfin admin password does not match: Jellyfin rejected "
                    + "the sign-in (HTTP 401). Enter the current password in "
                    + "Settings (Web interface access) and save — the app will "
                    + "replace the stored password and create the API key."
            ))
        }
        let key = try await client.findOrCreateAPIKey(
            appName: "MediaStack",
            userToken: token
        )
        try preparation.secrets.store.setSecret(
            key,
            for: ProvisioningSecretKey.jellyfinAPIKey
        )
        return key
    }

    private func ensureJellyfinLibraries(
        client: JellyfinClient,
        key: String,
        paths: ProvisioningPaths
    ) async throws {
        // Каталоги, которые уже индексирует существующая медиатека, под
        // любым именем. Проверка считает их тоже покрытыми, поэтому создание
        // второй медиатеки для того же пути лишь продублирует содержимое
        // в интерфейсе Jellyfin.
        var covered = try await client.libraries(apiKey: key)
            .flatMap(\.libraryLocations)

        var requested: [(name: String, collectionType: String?, path: String)] = [
            (name: "Movies", collectionType: "movies", path: paths.movies.path),
            (name: "TV", collectionType: "tvshows", path: paths.tv.path),
        ]
        for (index, extra) in paths.extraLibraries.enumerated() {
            requested.append((
                name: MSLocalization.text(
                    "Медиатека \(index + 1)",
                    "Library \(index + 1)"
                ),
                collectionType: nil,
                path: extra.path
            ))
        }

        for item in requested
        where !JellyfinLibraryCoverage.covers(locations: covered, path: item.path) {
            let created = try await client.ensureLibrary(
                name: item.name,
                collectionType: item.collectionType,
                paths: [item.path],
                apiKey: key
            )
            if created {
                covered.append(item.path)
            }
        }
    }

    // MARK: - Sonarr / Radarr

    private func sonarrSteps() -> [ProvisioningStep] {
        arrSteps(
            id: ComponentID("sonarr"),
            secretKey: ProvisioningSecretKey.sonarrAPIKey,
            kind: .sonarr
        )
    }

    private func radarrSteps() -> [ProvisioningStep] {
        arrSteps(
            id: ComponentID("radarr"),
            secretKey: ProvisioningSecretKey.radarrAPIKey,
            kind: .radarr
        )
    }

    private enum ArrKind {
        case sonarr
        case radarr

        var servarr: ServarrKind {
            self == .sonarr ? .sonarr : .radarr
        }

        var rootFolder: (ProvisioningPaths) -> URL {
            { self == .sonarr ? $0.tv : $0.movies }
        }
    }

    private func arrSteps(
        id: ComponentID,
        secretKey: String,
        kind: ArrKind
    ) -> [ProvisioningStep] {
        let preparation = self.preparation
        let auth = servarrAuthStep(
            id: id,
            secretKey: secretKey,
            kind: kind.servarr
        )

        let config = ProvisioningStep(id: "\(id.rawValue).config") { context in
            let key = try preparation.secrets.ensure(secretKey)
            try ServarrConfigFile.ensure(
                dataDirectory: context.layout.dataDirectory(id),
                values: .init(
                    port: preparation.port(for: id),
                    apiKey: key,
                    bindAddress: preparation.servarrBindAddress(for: id)
                )
            )
        }

        let rootFolder = ProvisioningStep(id: "\(id.rawValue).root-folder") { context in
            guard let key = try preparation.secrets.value(secretKey) else {
                throw ProvisioningStepError(message: MSLocalization.text(
                        "API-ключ \(kind.servarr.displayName) не найден",
                        "The \(kind.servarr.displayName) API key was not found"
                    ))
            }
            let paths = ProvisioningPaths(settings: context.settings, layout: context.layout)
            try paths.createDirectories()
            let client = ServarrClient(
                kind: kind.servarr,
                port: preparation.port(for: id),
                apiKey: key
            )
            try await client.ensureRootFolder(path: kind.rootFolder(paths).path)
        }

        let downloadClient = ProvisioningStep(id: "\(id.rawValue).download-client") { _ in
            guard let key = try preparation.secrets.value(secretKey),
                  let transmissionPassword = try preparation.secrets.value(
                    ProvisioningSecretKey.transmissionPassword
                  ) else {
                throw ProvisioningStepError(message: MSLocalization.text(
                        "Не хватает ключей для клиента загрузки",
                        "Download client credentials are incomplete"
                    ))
            }
            let client = ServarrClient(
                kind: kind.servarr,
                port: preparation.port(for: id),
                apiKey: key
            )
            let existing = try await client.downloadClients()
            if existing.contains(where: { $0["implementation"]?.stringValue == "Transmission" }) {
                return
            }
            let schema = try await client.downloadClientSchema()
            guard let template = schema
                .compactMap({ APISchemaTemplate($0, implementation: "Transmission") })
                .first else {
                throw ProvisioningStepError(
                    message: MSLocalization.text(
                        "\(kind.servarr.displayName) не поддерживает Transmission",
                        "\(kind.servarr.displayName) does not support Transmission"
                    )
                )
            }
            let overrides: [String: JSONValue] = [
                "host": "127.0.0.1",
                "port": .number(Double(preparation.port(for: ComponentID("transmission")))),
                "useSsl": false,
                "urlBase": "/transmission/",
                "username": .string(ProvisioningAccount.transmissionUsername),
                "password": .string(transmissionPassword),
                "addPaused": false,
            ]
            try await client.createDownloadClient(
                template: template,
                name: "Transmission",
                overrides: overrides
            )
        }

        return [config, auth, rootFolder, downloadClient]
    }

    /// Создаёт вход в Servarr до того, как компонент станет доступен из
    /// локальной сети. Чистая установка запускается без аутентификации,
    /// поэтому привязка ко всем интерфейсам сначала опубликовала бы открытый
    /// веб-интерфейс.
    private func servarrAuthStep(
        id: ComponentID,
        secretKey: String,
        kind: ServarrKind
    ) -> ProvisioningStep {
        let preparation = self.preparation

        return ProvisioningStep(id: "\(id.rawValue).auth") { _ in
            guard preparation.isExposedToLAN(id) else { return }

            let key = try preparation.secrets.ensure(secretKey)
            let password = try preparation.secrets.ensure(
                ProvisioningSecretKey.servarrPassword,
                kind: .password
            )
            let client = ServarrClient(
                kind: kind,
                port: preparation.port(for: id),
                apiKey: key
            )

            var host = try await client.hostConfig()
            let method = host["authenticationMethod"]?.stringValue?.lowercased() ?? ""
            let required = host["authenticationRequired"]?.stringValue?.lowercased() ?? ""
            let username = host["username"]?.stringValue ?? ""
            if (method == "forms" || method == "basic"),
               required == "enabled",
               !username.isEmpty {
                return
            }

            host["username"] = .string(ProvisioningAccount.servarrUsername)
            host["password"] = .string(password)
            host["passwordConfirmation"] = .string(password)
            host["authenticationMethod"] = .string("forms")
            host["authenticationRequired"] = .string("enabled")
            _ = try await client.updateHostConfig(host)
        }
    }

    // MARK: - Transmission

    private func transmissionSteps() -> [ProvisioningStep] {
        let preparation = self.preparation

        return [
            ProvisioningStep(id: "transmission.rpc") { context in
                guard let password = try preparation.secrets.value(
                    ProvisioningSecretKey.transmissionPassword
                ) else {
                    throw ProvisioningStepError(message: MSLocalization.text(
                        "Пароль RPC Transmission не найден",
                        "Transmission RPC password was not found"
                    ))
                }
                let client = TransmissionClient(
                    port: preparation.port(for: ComponentID("transmission")),
                    username: ProvisioningAccount.transmissionUsername,
                    password: password
                )
                let paths = ProvisioningPaths(settings: context.settings, layout: context.layout)
                let session = try await client.sessionGet()
                if session["download-dir"]?.stringValue != paths.downloads.path {
                    try await client.sessionSet([
                        "download-dir": .string(paths.downloads.path),
                    ])
                }
            },
        ]
    }

    // MARK: - Prowlarr

    private func prowlarrSteps() -> [ProvisioningStep] {
        let preparation = self.preparation
        let id = ComponentID("prowlarr")

        let config = ProvisioningStep(id: "prowlarr.config") { context in
            let key = try preparation.secrets.ensure(ProvisioningSecretKey.prowlarrAPIKey)
            try ServarrConfigFile.ensure(
                dataDirectory: context.layout.dataDirectory(id),
                values: .init(
                    port: preparation.port(for: id),
                    apiKey: key,
                    bindAddress: preparation.servarrBindAddress(for: id)
                )
            )
        }

        let auth = servarrAuthStep(
            id: id,
            secretKey: ProvisioningSecretKey.prowlarrAPIKey,
            kind: .prowlarr
        )

        let applications = ProvisioningStep(id: "prowlarr.applications") { _ in
            guard let key = try preparation.secrets.value(ProvisioningSecretKey.prowlarrAPIKey)
            else {
                throw ProvisioningStepError(message: MSLocalization.text(
                        "API-ключ Prowlarr не найден",
                        "The Prowlarr API key was not found"
                    ))
            }
            let client = ServarrClient(
                kind: .prowlarr,
                port: preparation.port(for: id),
                apiKey: key
            )
            let existing = try await client.applications()
            let schema = try await client.applicationSchema()

            for (kind, secretKey, implementation) in [
                (ServarrKind.sonarr, ProvisioningSecretKey.sonarrAPIKey, "Sonarr"),
                (ServarrKind.radarr, ProvisioningSecretKey.radarrAPIKey, "Radarr"),
            ] {
                let name = implementation
                if existing.contains(where: { $0["name"]?.stringValue == name }) {
                    continue
                }
                guard let apiKey = try preparation.secrets.value(secretKey),
                      let template = schema
                        .compactMap({ APISchemaTemplate($0, implementation: implementation) })
                        .first else {
                    throw ProvisioningStepError(
                        message: MSLocalization.text(
                            "Не удалось подготовить приложение \(implementation)",
                            "Failed to provision \(implementation)"
                        )
                    )
                }
                let overrides: [String: JSONValue] = [
                    "prowlarrUrl": .string(
                        "http://127.0.0.1:\(preparation.port(for: id))"
                    ),
                    "baseUrl": .string(
                        "http://127.0.0.1:\(preparation.port(for: ComponentID(kind.rawValue)))"
                    ),
                    "apiKey": .string(apiKey),
                ]
                try await client.createApplication(
                    template: template,
                    name: name,
                    overrides: overrides
                )
            }
        }

        let proxy = ProvisioningStep(id: "prowlarr.solver-proxy") { _ in
            guard let key = try preparation.secrets.value(ProvisioningSecretKey.prowlarrAPIKey)
            else {
                throw ProvisioningStepError(message: MSLocalization.text(
                        "API-ключ Prowlarr не найден",
                        "The Prowlarr API key was not found"
                    ))
            }
            let client = ServarrClient(
                kind: .prowlarr,
                port: preparation.port(for: id),
                apiKey: key
            )
            let existing = try await client.indexerProxies()
            if existing.contains(where: { $0["implementation"]?.stringValue == "FlareSolverr" }) {
                return
            }
            let schema = try await client.indexerProxySchema()
            guard let template = schema
                .compactMap({ APISchemaTemplate($0, implementation: "FlareSolverr") })
                .first else {
                throw ProvisioningStepError(message: MSLocalization.text(
                        "Prowlarr не поддерживает FlareSolverr",
                        "Prowlarr does not support FlareSolverr"
                    ))
            }
            let solverPort = preparation.port(for: ComponentID("solver"))
            try await client.createIndexerProxy(
                template: template,
                name: "MediaStack Solver",
                overrides: [
                    "host": .string("http://127.0.0.1:\(solverPort)/"),
                    "requestTimeout": 60,
                ]
            )
        }

        return [config, auth, applications, proxy]
    }

    // MARK: - Bazarr

    private func bazarrSteps() -> [ProvisioningStep] {
        let preparation = self.preparation
        let id = ComponentID("bazarr")

        let connections = ProvisioningStep(id: "bazarr.connections") { context in
            let client = BazarrClient(
                port: preparation.port(for: id),
                dataDirectory: context.layout.dataDirectory(id)
            )
            guard let apiKey = try preparation.secrets.value(
                ProvisioningSecretKey.bazarrAPIKey
            ) else {
                throw ProvisioningStepError(message: MSLocalization.text(
                        "API-ключ Bazarr не найден",
                        "The Bazarr API key was not found"
                    ))
            }
            guard let sonarrKey = try preparation.secrets.value(
                ProvisioningSecretKey.sonarrAPIKey
            ), let radarrKey = try preparation.secrets.value(
                ProvisioningSecretKey.radarrAPIKey
            ) else {
                throw ProvisioningStepError(message: MSLocalization.text(
                        "Ключи Sonarr/Radarr не найдены",
                        "Sonarr/Radarr keys were not found"
                    ))
            }
            try await client.configureArrConnections(
                apiKey: apiKey,
                sonarr: (
                    port: preparation.port(for: ComponentID("sonarr")),
                    apiKey: sonarrKey
                ),
                radarr: (
                    port: preparation.port(for: ComponentID("radarr")),
                    apiKey: radarrKey
                ),
                languages: ["ru", "en"]
            )
            try await client.ensureLanguageProfile(
                apiKey: apiKey,
                languages: ["ru", "en"]
            )
            // Пустой список проблем означает, что Bazarr принял обе инстанции
            // *arr и назначил языковой профиль; ошибки связи появились бы
            // здесь как проблемы корневого каталога.
            let issues = try await client.health(apiKey: apiKey)
            if !issues.isEmpty {
                let summary = issues
                    .compactMap { $0["issue"]?.stringValue }
                    .joined(separator: "; ")
                throw ProvisioningStepError(
                    message: MSLocalization.text(
                        "Bazarr сообщает о проблемах: \(summary)",
                        "Bazarr reports problems: \(summary)"
                    )
                )
            }
        }

        return [connections]
    }

    // MARK: - Seerr

    private func seerrSteps() -> [ProvisioningStep] {
        let preparation = self.preparation
        let id = ComponentID("seerr")

        // Оба id шагов выполняют одно и то же идемпотентное замыкание.
        // `seerr.setup` новый: ledger, записанные более старыми сборками, уже
        // отмечают `seerr.jellyfin` как выполненный, поэтому именно новый шаг
        // завершает настройку при обновлении.
        let configureJellyfin: @Sendable (ProvisioningContext) async throws -> Void = { context in
            let client = SeerrClient(
                port: preparation.port(for: id),
                dataDirectory: context.layout.dataDirectory(id)
            )
            let jellyfinSettings = try client.jellyfinSettings()
            let host = jellyfinSettings?["ip"]?.stringValue ?? ""
            let storedKey = jellyfinSettings?["apiKey"]?.stringValue ?? ""
            // Сброс данных Jellyfin пересоздаёт ключи сервера, в то время как
            // секция Seerr всё ещё выглядит настроенной: IP и синтаксически
            // валидный ключ остаются, но сервер отвечает 401. Проверяем
            // сохранённый ключ на живом сервере и входим снова, если он
            // отклонён, чтобы связь сошлась, а не осталась молча мёртвой.
            var stale = host.isEmpty || storedKey.isEmpty
            if !stale {
                let jellyfin = JellyfinClient(
                    port: preparation.port(for: ComponentID("jellyfin"))
                )
                let accepted = try await jellyfin.isAPIKeyValid(storedKey)
                stale = !accepted
            }
            if stale {
                guard let password = try preparation.secrets.value(
                    ProvisioningSecretKey.jellyfinAdminPassword
                ) else {
                    throw ProvisioningStepError(message: MSLocalization.text(
                        "Пароль администратора Jellyfin не найден",
                        "Jellyfin admin password was not found"
                    ))
                }
                // Обычный вход отклоняется, пока Seerr ещё имеет настроенный
                // хост, и даже за этой проверкой сохранился бы старый ключ;
                // `reconfigureJellyfin` сначала отвязывает медиасервер, чтобы
                // вход переписал ключ, привязку администратора и список
                // медиатек.
                try await client.reconfigureJellyfin(
                    hostname: "127.0.0.1",
                    port: preparation.port(for: ComponentID("jellyfin")),
                    username: ProvisioningAccount.jellyfinUsername,
                    password: password
                )
            }
            var key: String?
            for _ in 0..<40 {
                key = client.apiKey()
                if key != nil { break }
                try await Task.sleep(for: .milliseconds(500))
            }
            guard let key else {
                throw ProvisioningStepError(message: MSLocalization.text(
                        "Seerr не создал API-ключ",
                        "Seerr did not create an API key"
                    ))
            }
            try preparation.secrets.store.setSecret(
                key,
                for: ProvisioningSecretKey.seerrAPIKey
            )
            // Вход через API заполняет только `settings.jellyfin`;
            // веб-мастеру всё ещё нужны включённые медиатеки и флаг
            // инициализации.
            try await client.completeJellyfinSetup(apiKey: key)
        }

        let jellyfin = ProvisioningStep(
            id: "seerr.jellyfin",
            run: configureJellyfin
        )
        let setup = ProvisioningStep(
            id: "seerr.setup",
            run: configureJellyfin
        )

        let arrServers = ProvisioningStep(id: "seerr.arr") { context in
            guard let seerrKey = try preparation.secrets.value(
                ProvisioningSecretKey.seerrAPIKey
            ) else {
                throw ProvisioningStepError(message: MSLocalization.text(
                        "API-ключ Seerr не найден",
                        "The Seerr API key was not found"
                    ))
            }
            let paths = ProvisioningPaths(settings: context.settings, layout: context.layout)
            let client = SeerrClient(
                port: preparation.port(for: id),
                dataDirectory: context.layout.dataDirectory(id)
            )

            for (kind, secretKey, path) in [
                (ServarrKind.sonarr, ProvisioningSecretKey.sonarrAPIKey, paths.tv),
                (ServarrKind.radarr, ProvisioningSecretKey.radarrAPIKey, paths.movies),
            ] {
                guard let arrKey = try preparation.secrets.value(secretKey) else {
                    throw ProvisioningStepError(
                        message: MSLocalization.text(
                            "API-ключ \(kind.displayName) не найден",
                            "The \(kind.displayName) API key was not found"
                        )
                    )
                }
                let arr = ServarrClient(
                    kind: kind,
                    port: preparation.port(for: ComponentID(kind.rawValue)),
                    apiKey: arrKey
                )
                let profiles = try await arr.qualityProfiles()
                let profile = profiles.first(where: {
                    $0["name"]?.stringValue == "HD-1080p"
                }) ?? profiles.first
                let roots = try await arr.rootFolders()
                let root = roots.first(where: {
                    $0["path"]?.stringValue?
                        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        == path.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                }) ?? roots.first
                try await client.ensureArrServer(
                    kind: kind,
                    hostname: "127.0.0.1",
                    port: preparation.port(for: ComponentID(kind.rawValue)),
                    arrAPIKey: arrKey,
                    profileID: profile?["id"]?.intValue ?? 1,
                    profileName: profile?["name"]?.stringValue ?? "HD-1080p",
                    rootFolder: root?["path"]?.stringValue ?? path.path,
                    apiKey: seerrKey
                )
            }
        }

        return [jellyfin, setup, arrServers]
    }
}

struct ProvisioningStepError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private extension HTTPError {
    /// Доступный сервис отклонил наши учётные данные, а не упал.
    var isUnauthorized: Bool {
        if case let .status(code, _) = self {
            return code == 401 || code == 403
        }
        return false
    }
}
