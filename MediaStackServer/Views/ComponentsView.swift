import SwiftUI

struct ComponentsView: View {
    @Bindable var model: AppModel

    var body: some View {
        List {
            if model.components.isEmpty {
                ContentUnavailableView(
                    model.localization[.componentsEmpty],
                    systemImage: "square.stack.3d.up.slash"
                )
            }
            ForEach(model.components) { manifest in
                ComponentRow(model: model, manifest: manifest)
                    .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
            }
        }
        .listStyle(.inset)
        .navigationTitle(model.localization[.componentsTitle])
        .toolbar {
            ToolbarItemGroup {
                Button {
                    Task { await model.startAll() }
                } label: {
                    Label(model.localization[.actionStartAll], systemImage: "play.fill")
                }
                Button {
                    Task { await model.stopAll() }
                } label: {
                    Label(model.localization[.actionStopAll], systemImage: "stop.fill")
                }
            }
        }
    }
}

private struct ComponentRow: View {
    @Bindable var model: AppModel
    let manifest: ComponentManifest
    @State private var confirmingDataReset = false

    var body: some View {
        let status = model.status(for: manifest.componentID)
        let busy = model.busy.contains(manifest.componentID)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(manifest.displayName).font(.headline)
                        if !manifest.required {
                            Text(model.localization[.genericOptional])
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                        }
                    }
                    Text(manifest.id)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                ComponentStateBadge(state: status.state, localization: model.localization)
            }

            HStack(spacing: 18) {
                LabeledValue(
                    label: model.localization[.componentsVersion],
                    value: status.version ?? manifest.version
                )
                LabeledValue(
                    label: model.localization[.componentsPort],
                    value: "\(status.port ?? manifest.defaultPort)"
                )
                if let pid = status.pid {
                    LabeledValue(label: model.localization[.genericPid], value: "\(pid)")
                }
                if let code = status.lastExitCode, code != 0 {
                    LabeledValue(
                        label: model.localization[.genericExitCode],
                        value: "\(code)",
                        tint: .red
                    )
                }
                Spacer()
            }

            if let error = status.error, !error.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            if let outcome = model.lastOutcomes[manifest.componentID] {
                ProvisioningOutcomeLine(outcome: outcome, localization: model.localization)
            }

            HStack(spacing: 8) {
                if status.state.isRunning {
                    Button(model.localization[.actionOpen]) {
                        Task { await model.openWeb(manifest.componentID) }
                    }
                    Button(model.localization[.actionStop]) {
                        Task { await model.stop(manifest.componentID) }
                    }
                    .disabled(busy)
                } else {
                    Button(model.localization[.actionStart]) {
                        Task { await model.start(manifest.componentID) }
                    }
                    .disabled(busy || status.state == .unavailable)
                }
                Button(model.localization[.actionRestart]) {
                    Task { await model.restart(manifest.componentID) }
                }
                .disabled(busy || !status.state.isRunning)
                Button(model.localization[.actionShowLog]) {
                    model.showLog(for: manifest.componentID)
                }
                if manifest.id == "jellyfin" {
                    // The operation is destructive and starts from Jellyfin;
                    // other components get their buttons later (proposal.md).
                    let resetAllowed = !busy && status.state == .stopped
                    Button(model.localization[.actionResetData]) {
                        confirmingDataReset = true
                    }
                    .disabled(!resetAllowed)
                    .help(
                        resetAllowed
                            ? model.localization[.componentsResetConfirmMessage]
                            : model.localization[.componentsResetNeedsStop]
                    )
                }
                if busy {
                    ProgressView().controlSize(.small)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .confirmationDialog(
                model.localization.format(.componentsResetConfirmTitle, manifest.displayName),
                isPresented: $confirmingDataReset,
                titleVisibility: .visible
            ) {
                Button(model.localization[.actionResetData], role: .destructive) {
                    Task { await model.resetData(manifest.componentID) }
                }
                Button(model.localization[.actionCancel], role: .cancel) {}
            } message: {
                Text(model.localization[.componentsResetConfirmMessage])
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
    }
}

private struct LabeledValue: View {
    let label: String
    let value: String
    var tint: Color = .secondary

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption2).foregroundStyle(.tertiary)
            Text(value)
                .font(.caption.monospaced())
                .foregroundStyle(tint)
                .textSelection(.enabled)
        }
    }
}

struct ProvisioningOutcomeLine: View {
    let outcome: ProvisioningOutcome
    let localization: Localization

    var body: some View {
        switch outcome {
        case let .completed(executed):
            Label(
                executed == 0
                    ? localization[.integrationsOk]
                    : "\(localization[.integrationsOk]) (\(executed))",
                systemImage: "checkmark.seal.fill"
            )
            .font(.caption)
            .foregroundStyle(.green)
        case let .skipped(reason):
            Label(reason, systemImage: "minus.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        case let .failed(step, message):
            Label("\(step): \(message)", systemImage: "xmark.octagon.fill")
                .font(.caption)
                .foregroundStyle(.red)
                .textSelection(.enabled)
        }
    }
}
