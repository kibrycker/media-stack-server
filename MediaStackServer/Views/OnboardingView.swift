import SwiftUI

struct OnboardingView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            progress
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    content
                }
                .padding(28)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .frame(width: 620, height: 520)
        .interactiveDismissDisabled(true)
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(model.localization[.onboardingTitle])
                    .font(.headline)
                Spacer()
                Text("\(stepIndex + 1) / \(visibleSteps.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(
                value: Double(stepIndex + 1),
                total: Double(visibleSteps.count)
            )
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private var visibleSteps: [OnboardingStep] {
        OnboardingStep.allCases.filter { $0 != .done }
    }

    private var stepIndex: Int {
        visibleSteps.firstIndex(of: model.onboardingStep) ?? 0
    }

    @ViewBuilder
    private var content: some View {
        switch model.onboardingStep {
        case .welcome:
            stepHeader(
                symbol: "play.rectangle.on.rectangle.fill",
                title: model.localization[.onboardingWelcomeTitle],
                body: model.localization[.onboardingWelcomeBody]
            )
            VStack(alignment: .leading, spacing: 10) {
                ForEach(model.components) { manifest in
                    Label(
                        "\(manifest.displayName) \(manifest.version)",
                        systemImage: "checkmark.circle.fill"
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
            }

        case .compatibility:
            let report = CompatibilityChecker.check()
            stepHeader(
                symbol: report.isSupported
                    ? "checkmark.seal.fill"
                    : "xmark.octagon.fill",
                title: model.localization[.onboardingCompatibilityTitle],
                body: report.isSupported
                    ? model.localization[.onboardingSupported]
                    : model.localization[.onboardingUnsupported]
            )
            VStack(alignment: .leading, spacing: 6) {
                detailRow(model.localization[.genericArchitecture], report.architecture)
                detailRow(model.localization[.genericMacOS], report.osVersion)
                ForEach(report.issues, id: \.self) { issue in
                    Label(issue, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))

        case .directories:
            stepHeader(
                symbol: "folder.fill",
                title: model.localization[.onboardingDirectoriesTitle],
                body: model.localization[.onboardingDirectoriesBody]
            )
            VStack(alignment: .leading, spacing: 12) {
                Text(model.localization[.settingsMediaDirectories])
                    .font(.subheadline.weight(.semibold))
                ForEach(Array(model.onboardingDraft.mediaDirectories.enumerated()), id: \.offset) { index, path in
                    HStack {
                        Text(path)
                            .font(.callout.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button {
                            model.onboardingDraft.mediaDirectories.remove(at: index)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.plain)
                    }
                }
                Button {
                    model.chooseDirectory(current: "") { path in
                        model.onboardingDraft.mediaDirectories.append(path)
                    }
                } label: {
                    Label(model.localization[.actionAddDirectory], systemImage: "plus")
                }

                Divider()

                Text(model.localization[.settingsDownloadDirectory])
                    .font(.subheadline.weight(.semibold))
                HStack {
                    Text(
                        model.onboardingDraft.downloadDirectory.isEmpty
                            ? "—"
                            : model.onboardingDraft.downloadDirectory
                    )
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    Spacer()
                    Button {
                        model.chooseDirectory(
                            current: model.onboardingDraft.downloadDirectory
                        ) { path in
                            model.onboardingDraft.downloadDirectory = path
                        }
                    } label: {
                        Label(model.localization[.actionAddDirectory], systemImage: "folder")
                    }
                }
            }

        case .ports:
            stepHeader(
                symbol: "network",
                title: model.localization[.onboardingPortsTitle],
                body: model.localization[.onboardingPortsBody]
            )
            VStack(spacing: 6) {
                ForEach(model.components) { manifest in
                    HStack {
                        Text(manifest.displayName)
                        Spacer()
                        Text(
                            "\(model.settingsDraft.ports[manifest.id] ?? manifest.defaultPort)"
                        )
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                    }
                    if manifest.id != model.components.last?.id {
                        Divider()
                    }
                }
            }
            .padding(14)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))

        case .start:
            stepHeader(
                symbol: "bolt.fill",
                title: model.localization[.onboardingStartTitle],
                body: model.localization[.onboardingStartBody]
            )
            if model.onboardingBusy {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(model.localization[.busyLabel])
                        .foregroundStyle(.secondary)
                }
            }

        case .done:
            EmptyView()
        }
    }

    private func stepHeader(symbol: String, title: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 34))
                .foregroundStyle(.tint)
            Text(title)
                .font(.title2.bold())
            Text(body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospaced()
        }
        .font(.callout)
    }

    private var footer: some View {
        HStack {
            Button(model.localization[.onboardingSkip]) {
                Task { await model.skipOnboarding() }
            }
            .disabled(model.onboardingBusy)

            Spacer()

            if stepIndex > 0 {
                Button(model.localization[.actionBack]) {
                    goBack()
                }
                .disabled(model.onboardingBusy)
            }

            Button(primaryTitle) {
                Task { await model.advanceOnboarding() }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(model.onboardingBusy || !canContinue)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private var primaryTitle: String {
        model.onboardingStep == .start
            ? model.localization[.onboardingFinish]
            : model.localization[.actionContinue]
    }

    private var canContinue: Bool {
        switch model.onboardingStep {
        case .compatibility:
            CompatibilityChecker.check().isSupported
        case .directories:
            !model.onboardingDraft.downloadDirectory.isEmpty
        default:
            true
        }
    }

    private func goBack() {
        let index = max(0, stepIndex - 1)
        model.onboardingStep = visibleSteps[index]
    }
}
