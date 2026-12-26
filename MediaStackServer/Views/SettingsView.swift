import AppKit
import SwiftUI

struct SettingsView: View {
    @Bindable var model: AppModel
    @State private var revealedPasswords: Set<String> = []

    var body: some View {
        Form {
            generalSection
            directoriesSection
            portsSection
            networkSection
            proxySection
            credentialsSection
            loggingSection
            updatesSection
            languageSection
            diagnosticsSection
        }
        .formStyle(.grouped)
        .navigationTitle(model.localization[.settingsTitle])
        .task {
            model.refreshBrowserOptions()
            // Система могла изменить пункт входа, пока приложение работало
            // (Системные настройки, обновление, переместившее бандл).
            model.refreshLoginItemState()
        }
        .toolbar {
            ToolbarItem {
                Button(model.localization[.actionApply]) {
                    Task { await model.applySettings() }
                }
                .keyboardShortcut("s", modifiers: .command)
            }
        }
    }

    private var generalSection: some View {
        Section(model.localization[.settingsGeneral]) {
            LabeledContent(model.localization[.settingsChannel]) {
                Picker("", selection: $model.settingsDraft.updates.channel) {
                    Text(model.localization[.settingsStable]).tag(UpdateChannel.stable)
                    Text(model.localization[.settingsBeta]).tag(UpdateChannel.beta)
                }
                .labelsHidden()
                .frame(maxWidth: 160)
                .accessibilityLabel(Text(model.localization[.settingsChannel]))
            }
            Text(model.localization[.settingsRestartWarning])
                .font(.caption)
                .foregroundStyle(.secondary)

            LabeledContent(model.localization[.settingsBrowser]) {
                Picker("", selection: browserBinding) {
                    Text(model.localization[.settingsBrowserDefault])
                        .tag(Optional<String>.none)
                    ForEach(model.browserOptions) { option in
                        Text(option.displayName)
                            .tag(option.bundleIdentifier)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 220)
                .accessibilityLabel(Text(model.localization[.settingsBrowser]))
            }
            if model.selectedBrowserMissing {
                Label(
                    model.localization[.settingsBrowserMissing],
                    systemImage: "exclamationmark.triangle"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }
            Text(model.localization[.settingsBrowserHint])
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle(
                model.localization[.settingsStartComponentsAtLaunch],
                isOn: $model.settingsDraft.startComponentsAtLaunch
            )
            Text(model.localization[.settingsStartComponentsAtLaunchHint])
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle(
                model.localization[.settingsLaunchAtLogin],
                isOn: $model.settingsDraft.launchAtLogin
            )
            Text(model.localization[.settingsLaunchAtLoginHint])
                .font(.caption)
                .foregroundStyle(.secondary)

            LabeledContent(model.localization[.settingsInterfaceMode]) {
                Picker("", selection: $model.settingsDraft.interfaceMode) {
                    Text(model.localization[.settingsInterfaceModeDock])
                        .tag(InterfaceMode.dock)
                    Text(model.localization[.settingsInterfaceModeMenuBar])
                        .tag(InterfaceMode.menuBar)
                }
                .labelsHidden()
                .frame(maxWidth: 180)
                .accessibilityLabel(Text(model.localization[.settingsInterfaceMode]))
            }
            Text(model.localization[.settingsInterfaceModeHint])
                .font(.caption)
                .foregroundStyle(.secondary)
            loginItemStatusRow
        }
    }

    /// Сохранённый флаг `launchAtLogin` — лишь намерение; эта строка показывает,
    /// что система сообщает на самом деле, чтобы отказ или изменение, сделанное
    /// мимо приложения, были видны, а не скрыты.
    @ViewBuilder
    private var loginItemStatusRow: some View {
        switch model.loginItemState {
        case .enabled:
            Label(
                model.localization[.loginItemStatusEnabled],
                systemImage: "checkmark.circle"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        case .notRegistered:
            Label(
                model.localization[.loginItemStatusNotRegistered],
                systemImage: "circle"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        case .requiresApproval:
            Label(
                model.localization[.loginItemStatusRequiresApproval],
                systemImage: "exclamationmark.triangle"
            )
            .font(.caption)
            .foregroundStyle(.orange)
            Button(model.localization[.loginItemOpenSystemSettings]) {
                model.openLoginItemSystemSettings()
            }
            .font(.caption)
        case .notFound:
            Label(
                model.localization[.loginItemStatusNotFound],
                systemImage: "exclamationmark.triangle"
            )
            .font(.caption)
            .foregroundStyle(.orange)
            Text(model.localization[.loginItemInstallHint])
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if let error = model.loginItemError {
            Label(
                model.localization.format(.loginItemStatusError, error),
                systemImage: "xmark.circle"
            )
            .font(.caption)
            .foregroundStyle(.red)
        }
    }

    private var directoriesSection: some View {
        Section(model.localization[.settingsMediaDirectories]) {
            ForEach(Array(model.settingsDraft.mediaDirectories.enumerated()), id: \.offset) { index, path in
                HStack {
                    Text(path)
                        .font(.callout.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer()
                    Button {
                        model.settingsDraft.mediaDirectories.remove(at: index)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(model.localization[.settingsRemove]))
                }
            }
            Button {
                model.chooseDirectory(current: "") { path in
                    model.settingsDraft.mediaDirectories.append(path)
                }
            } label: {
                Label(model.localization[.actionAddDirectory], systemImage: "plus")
            }

            LabeledContent(model.localization[.settingsDownloadDirectory]) {
                HStack {
                    Text(
                        model.settingsDraft.downloadDirectory.isEmpty
                            ? "—"
                            : model.settingsDraft.downloadDirectory
                    )
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 320, alignment: .trailing)
                    Button {
                        model.chooseDirectory(current: model.settingsDraft.downloadDirectory) { path in
                            model.settingsDraft.downloadDirectory = path
                        }
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var portsSection: some View {
        Section(model.localization[.settingsPorts]) {
            ForEach(model.components) { manifest in
                LabeledContent {
                    VStack(alignment: .trailing, spacing: 2) {
                        TextField(
                            "",
                            value: portBinding(manifest),
                            format: .number.grouping(.never)
                        )
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                        .multilineTextAlignment(.trailing)
                        if let issue = model.portIssue(for: manifest.id) {
                            Text(issue)
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        Text(manifest.displayName)
                        Toggle(
                            model.localization[.settingsAutoStart],
                            isOn: autoStartBinding(manifest)
                        )
                        .toggleStyle(.checkbox)
                        .font(.caption)
                    }
                }
            }
            if !model.settingsIssues.isEmpty {
                ForEach(model.settingsIssues, id: \.field) { issue in
                    Label(issue.description, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    private var networkSection: some View {
        Section(model.localization[.settingsNetwork]) {
            Toggle(
                model.localization[.settingsAllowLAN],
                isOn: $model.settingsDraft.network.allowLANAccess
            )
            if model.settingsDraft.network.allowLANAccess {
                ForEach(model.components) { manifest in
                    VStack(alignment: .leading, spacing: 2) {
                        Toggle(
                            manifest.displayName,
                            isOn: lanBinding(manifest)
                        )
                        .toggleStyle(.checkbox)

                        if let url = model.runtime.lanWebURL(
                            for: manifest.componentID,
                            settings: model.settingsDraft
                        ) {
                            Text(url.absoluteString)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            Text(model.localization[.settingsLANHint])
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var proxySection: some View {
        Section(model.localization[.settingsSolverProxy]) {
            Toggle(
                model.localization[.settingsProxyEnabled],
                isOn: $model.settingsDraft.proxy.enabled
            )

            LabeledContent(model.localization[.settingsProxyServer]) {
                TextField(
                    "http://host:port",
                    text: $model.settingsDraft.proxy.server
                )
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 260)
                .disabled(!model.settingsDraft.proxy.enabled)
            }
            if let issue = model.settingsIssues.first(where: {
                $0.field == "proxy.server"
            }) {
                Text(issue.message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            LabeledContent(model.localization[.settingsProxyUsername]) {
                TextField("", text: $model.settingsDraft.proxy.username)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 220)
                    .disabled(!model.settingsDraft.proxy.enabled)
            }

            LabeledContent(model.localization[.settingsProxyPassword]) {
                VStack(alignment: .trailing, spacing: 4) {
                    HStack(spacing: 8) {
                        SecureField(
                            model.localization[.settingsProxyPasswordPlaceholder],
                            text: $model.proxyPasswordDraft
                        )
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                        .disabled(!model.settingsDraft.proxy.enabled)
                        .onChange(of: model.proxyPasswordDraft) { _, value in
                            if !value.isEmpty {
                                model.clearProxyPassword = false
                            }
                        }

                        if model.hasSolverProxyPassword
                            && !model.clearProxyPassword {
                            Button {
                                model.clearProxyPassword = true
                                model.proxyPasswordDraft = ""
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help(model.localization[.settingsProxyRemovePassword])
                            .accessibilityLabel(
                                Text(model.localization[.settingsProxyRemovePassword])
                            )
                        }
                    }
                    if model.clearProxyPassword {
                        Text(model.localization[.settingsProxyClearPending])
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if model.hasSolverProxyPassword {
                        Text(model.localization[.settingsProxyPasswordSaved])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Text(model.localization[.settingsProxyMetadata])
                .font(.callout)
            ForEach(ProxySettings.metadataComponentIDs, id: \.self) { component in
                Toggle(
                    metadataComponentTitle(component),
                    isOn: metadataBinding(component)
                )
                .toggleStyle(.checkbox)
                .disabled(!model.settingsDraft.proxy.enabled)
            }

            LabeledContent(model.localization[.settingsProxyBypass]) {
                TextField(
                    "host, 10.1.0.0/24",
                    text: $model.settingsDraft.proxy.bypassHosts
                )
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 260)
                .disabled(!model.settingsDraft.proxy.enabled)
            }

            Text(model.localization[.settingsProxyHint])
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var credentialsSection: some View {
        Section(model.localization[.settingsCredentials]) {
            ForEach(
                [
                    ComponentID("jellyfin"),
                    ComponentID("radarr"),
                    ComponentID("sonarr"),
                    ComponentID("prowlarr"),
                    ComponentID("transmission"),
                    ComponentID("bazarr"),
                ],
                id: \.rawValue
            ) { id in
                if let credential = model.runtime.webCredential(for: id) {
                    LabeledContent {
                        HStack(spacing: 8) {
                            Text(
                                revealedPasswords.contains(id.rawValue)
                                    ? credential.password
                                    : String(repeating: "•", count: 12)
                            )
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                            .privacySensitive()

                            Button {
                                togglePassword(id)
                            } label: {
                                Image(
                                    systemName: revealedPasswords.contains(id.rawValue)
                                        ? "eye.slash"
                                        : "eye"
                                )
                            }
                            .buttonStyle(.borderless)
                            .help(
                                model.localization[
                                    revealedPasswords.contains(id.rawValue)
                                        ? .settingsHidePassword
                                        : .settingsShowPassword
                                ]
                            )
                            .accessibilityLabel(
                                Text(model.localization[
                                    revealedPasswords.contains(id.rawValue)
                                        ? .settingsHidePassword
                                        : .settingsShowPassword
                                ])
                            )

                            Button {
                                copyPassword(credential.password)
                            } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .buttonStyle(.borderless)
                            .help(model.localization[.settingsCopyPassword])
                            .accessibilityLabel(Text(model.localization[.settingsCopyPassword]))
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(displayName(for: id))
                            Text(
                                "\(model.localization[.settingsUsername]): \(credential.username)"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            LabeledContent(model.localization[.settingsJellyfinPassword]) {
                HStack(spacing: 8) {
                    SecureField(
                        model.localization[.settingsJellyfinPasswordPlaceholder],
                        text: $model.jellyfinAdminPasswordDraft
                    )
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)

                    if model.hasJellyfinAdminPassword
                        && model.jellyfinAdminPasswordDraft.isEmpty {
                        Label(
                            model.localization[.settingsJellyfinPasswordSaved],
                            systemImage: "checkmark.circle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.green)
                    }
                }
            }

            Text(model.localization[.settingsJellyfinPasswordHint])
                .font(.caption)
                .foregroundStyle(.secondary)

            Text(model.localization[.settingsCredentialsHint])
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func displayName(for id: ComponentID) -> String {
        model.components.first { $0.componentID == id }?.displayName ?? id.rawValue
    }

    private func togglePassword(_ id: ComponentID) {
        if revealedPasswords.contains(id.rawValue) {
            revealedPasswords.remove(id.rawValue)
        } else {
            revealedPasswords.insert(id.rawValue)
        }
    }

    private func copyPassword(_ password: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(password, forType: .string)
        model.notice = AppModel.Notice(
            kind: .success,
            text: model.localization[.settingsPasswordCopied]
        )
    }

    private var loggingSection: some View {
        Section(model.localization[.settingsLogging]) {
            LabeledContent(model.localization[.settingsLogLevel]) {
                Picker("", selection: $model.settingsDraft.logging.level) {
                    ForEach(LogLevel.allCases, id: \.self) { level in
                        Text(level.rawValue.uppercased()).tag(level)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 140)
                .accessibilityLabel(Text(model.localization[.settingsLogLevel]))
            }
            Text(model.localization[.settingsLogLevelHint])
                .font(.caption)
                .foregroundStyle(.secondary)
            LabeledContent(model.localization[.settingsMaxFileSize]) {
                TextField(
                    "",
                    value: $model.settingsDraft.logging.maxFileSizeBytes,
                    format: .number.grouping(.never)
                )
                .textFieldStyle(.roundedBorder)
                .frame(width: 120)
                .multilineTextAlignment(.trailing)
            }
            LabeledContent(model.localization[.settingsMaxFiles]) {
                TextField(
                    "",
                    value: $model.settingsDraft.logging.maxFiles,
                    format: .number.grouping(.never)
                )
                .textFieldStyle(.roundedBorder)
                .frame(width: 80)
                .multilineTextAlignment(.trailing)
            }
            Toggle(
                model.localization[.settingsRedact],
                isOn: $model.settingsDraft.logging.redactSecrets
            )
        }
    }

    private var updatesSection: some View {
        Section(model.localization[.settingsUpdates]) {
            Toggle(
                model.localization[.settingsCheckAutomatically],
                isOn: $model.settingsDraft.updates.checkAutomatically
            )
            Text(model.localization[.settingsAutoUpdateComponents])
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(model.components) { manifest in
                Toggle(
                    manifest.displayName,
                    isOn: autoUpdateBinding(manifest)
                )
                .toggleStyle(.checkbox)
                .font(.callout)
            }
        }
    }

    private var languageSection: some View {
        Section(model.localization[.settingsLanguage]) {
            Picker("", selection: Binding(
                get: { model.localization.language },
                set: { model.localization.language = $0 }
            )) {
                ForEach(Localization.Language.allCases) { language in
                    Text(language.title).tag(language)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel(Text(model.localization[.settingsLanguage]))
        }
    }

    private var diagnosticsSection: some View {
        Section {
            Button {
                Task { await model.exportDiagnostics() }
            } label: {
                Label(
                    model.localization[.actionExportDiagnostics],
                    systemImage: "stethoscope"
                )
            }
        }
    }

    // MARK: - Привязки

    private var browserBinding: Binding<String?> {
        Binding(
            get: {
                guard let selected = model.settingsDraft.browser.bundleIdentifier,
                      model.browserOptions.contains(where: {
                          $0.bundleIdentifier == selected
                      }) else {
                    return nil
                }
                return selected
            },
            set: { model.settingsDraft.browser.bundleIdentifier = $0 }
        )
    }

    private func portBinding(_ manifest: ComponentManifest) -> Binding<Int> {
        Binding(
            get: { model.settingsDraft.ports[manifest.id] ?? manifest.defaultPort },
            set: { model.settingsDraft.ports[manifest.id] = $0 }
        )
    }

    private func autoStartBinding(_ manifest: ComponentManifest) -> Binding<Bool> {
        Binding(
            get: { model.settingsDraft.isAutoStart(manifest) },
            set: { model.settingsDraft.autoStart[manifest.id] = $0 }
        )
    }

    private func metadataComponentTitle(_ component: String) -> String {
        model.components.first { $0.id == component }?.displayName ?? component
    }

    private func metadataBinding(_ component: String) -> Binding<Bool> {
        Binding(
            get: {
                model.settingsDraft.proxy.metadataComponents.contains(component)
            },
            set: { isOn in
                var list = model.settingsDraft.proxy.metadataComponents
                if isOn {
                    if !list.contains(component) { list.append(component) }
                } else {
                    list.removeAll { $0 == component }
                }
                // Сохраняем канонический порядок, чтобы проверки равенства
                // не натыкались на перестановки.
                model.settingsDraft.proxy.metadataComponents =
                    ProxySettings.metadataComponentIDs.filter { list.contains($0) }
            }
        )
    }

    private func lanBinding(_ manifest: ComponentManifest) -> Binding<Bool> {
        Binding(
            get: {
                model.settingsDraft.network.lanComponents.contains(manifest.id)
            },
            set: { isOn in
                var list = model.settingsDraft.network.lanComponents
                if isOn {
                    if !list.contains(manifest.id) { list.append(manifest.id) }
                } else {
                    list.removeAll { $0 == manifest.id }
                }
                model.settingsDraft.network.lanComponents = list
            }
        )
    }

    private func autoUpdateBinding(_ manifest: ComponentManifest) -> Binding<Bool> {
        Binding(
            get: {
                model.settingsDraft.updates.autoUpdateComponents.contains(manifest.id)
            },
            set: { isOn in
                var list = model.settingsDraft.updates.autoUpdateComponents
                if isOn {
                    if !list.contains(manifest.id) { list.append(manifest.id) }
                } else {
                    list.removeAll { $0 == manifest.id }
                }
                model.settingsDraft.updates.autoUpdateComponents = list
            }
        )
    }
}
