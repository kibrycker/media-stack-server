import SwiftUI

struct IntegrationsView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if model.integrations.isEmpty {
                ContentUnavailableView {
                    Label(model.localization[.integrationsEmpty], systemImage: "link")
                } description: {
                    Text(model.localization[.integrationsCheckAll])
                } actions: {
                    Button(model.localization[.integrationsCheckAll]) {
                        Task { await model.refreshIntegrations() }
                    }
                    .disabled(model.isCheckingIntegrations)
                }
            } else {
                List(model.integrations) { check in
                    IntegrationRow(model: model, check: check)
                        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                }
                .listStyle(.inset)
            }
        }
        .navigationTitle(model.localization[.integrationsTitle])
        .toolbar {
            ToolbarItemGroup {
                Button {
                    Task { await model.refreshIntegrations() }
                } label: {
                    Label(model.localization[.integrationsCheckAll], systemImage: "arrow.clockwise")
                }
                .disabled(model.isCheckingIntegrations)

                Button {
                    Task { await model.repairAllIntegrations() }
                } label: {
                    Label(model.localization[.actionRepairAll], systemImage: "wrench.and.screwdriver")
                }
                .disabled(model.isCheckingIntegrations)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.localization[.integrationsTitle])
                .font(.largeTitle.bold())
            Text(model.localization[.integrationsSolverManual])
                .foregroundStyle(.secondary)
                .font(.callout)
            HStack(spacing: 12) {
                if model.isCheckingIntegrations {
                    ProgressView().controlSize(.small)
                    Text(model.localization[.busyLabel]).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(model.localization[.actionManualChallenge]) {
                    model.manualChallengeURL = ""
                    model.showManualChallenge = true
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
    }
}

private struct IntegrationRow: View {
    @Bindable var model: AppModel
    let check: IntegrationCheck

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .font(.title3)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(check.link.title)
                    .font(.subheadline.weight(.semibold))
                HStack(spacing: 6) {
                    Text(check.link.source.rawValue)
                    if let target = check.link.target {
                        Image(systemName: "arrow.right").font(.caption2)
                        Text(target.rawValue)
                    }
                }
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                if case let .broken(message) = check.state {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                if case let .unknown(reason) = check.state {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                // The engine's verdict for the last repair attempt: why pressing
                // Repair did not change anything.
                if let note = model.repairNotes[check.link.id] {
                    ProvisioningOutcomeLine(
                        outcome: note,
                        localization: model.localization
                    )
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 6) {
                IntegrationStateBadge(state: check.state, localization: model.localization)
                if check.state.isBroken {
                    Button(model.localization[.actionRepair]) {
                        Task { await model.repair(check) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(model.isCheckingIntegrations)
                }
            }
        }
    }

    private var symbol: String {
        switch check.link.kind {
        case .libraries: "film.stack"
        case .downloadClient: "arrow.down.circle"
        case .application: "square.stack.3d.up"
        case .indexerProxy: "magnifyingglass.circle"
        case .arrConnection: "arrow.triangle.branch"
        case .mediaServer: "play.tv"
        }
    }

    private var tint: Color {
        switch check.state {
        case .ok: .green
        case .broken: .orange
        case .unknown: .secondary
        }
    }
}
