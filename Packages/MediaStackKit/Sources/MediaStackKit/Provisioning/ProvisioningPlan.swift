import Foundation

/// Builds the ordered, idempotent provisioning steps for every component.
///
/// Steps are closures instead of classes so the plan stays a value that can be
/// created from the current settings. The ledger decides which ones already ran;
/// each step is still written to converge when executed again.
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
                // Older ledgers already mark `jellyfin.api-key` as completed, so
                // a token the server no longer knows cannot be replaced by that
                // step. Recreate it here and retry once.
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

    /// Returns a Jellyfin API key that the running server accepts.
    ///
    /// The value in Keychain is not trusted forever: a rebuilt database or a
    /// deleted key leaves it syntactically valid but rejected with `401`. When
    /// validation fails the key is recreated through an admin session instead
    /// of silently reusing it.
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
            // The stored password simply is not the one the server knows: the
            // Jellyfin data came from another Mac while the Keychain did not,
            // or the password was changed in the web UI. Left as a bare `401`
            // this reads like a broken server instead of a wrong password.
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
        // Folders an existing library already indexes, under any name. The
        // check counts those as covered too, so creating a second library for
        // the same path would only duplicate the content in the Jellyfin UI.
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

    /// Creates the Servarr login before the component becomes reachable from
    /// the local network. A fresh install starts without authentication, so
    /// binding to all interfaces first would publish an open web UI.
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
            // An empty health list means Bazarr accepted both *arr instances and
            // has a language profile assigned; connectivity errors would appear
            // as root-folder issues here.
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

        // Both step ids run the same idempotent closure. `seerr.setup` is new:
        // ledgers written by older builds already mark `seerr.jellyfin` as
        // completed, so the new step is what finishes setup on upgrade.
        let configureJellyfin: @Sendable (ProvisioningContext) async throws -> Void = { context in
            let client = SeerrClient(
                port: preparation.port(for: id),
                dataDirectory: context.layout.dataDirectory(id)
            )
            let jellyfinSettings = try client.jellyfinSettings()
            let host = jellyfinSettings?["ip"]?.stringValue ?? ""
            let storedKey = jellyfinSettings?["apiKey"]?.stringValue ?? ""
            // A Jellyfin data reset rebuilds the server's keys while Seerr's
            // section still looks configured: the IP and a syntactically valid
            // key remain, but the server answers 401. Validate the stored key
            // against the live server and log in again when it was rejected,
            // so the link converges instead of staying silently dead.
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
                // A plain login is rejected while Seerr still has a host
                // configured and, even past that guard, would keep the old
                // key; `reconfigureJellyfin` detaches the media server first
                // so the sign-in rewrites the key, the admin binding and the
                // library list.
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
            // The API login only fills `settings.jellyfin`; the web wizard
            // still needs enabled libraries and the initialized flag.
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
    /// A reachable service rejected our credentials rather than failing.
    var isUnauthorized: Bool {
        if case let .status(code, _) = self {
            return code == 401 || code == 403
        }
        return false
    }
}
