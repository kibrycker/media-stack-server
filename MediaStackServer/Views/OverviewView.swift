import SwiftUI

struct OverviewView: View {
    @Bindable var model: AppModel

    private var running: Int { model.runningCount }
    private var total: Int { model.components.count }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                summary
                if !problems.isEmpty {
                    problemsPanel
                }
                componentsPanel
            }
            .padding(24)
            .frame(maxWidth: 980, alignment: .leading)
        }
        .navigationTitle(model.localization[.sidebarOverview])
        .toolbar {
            ToolbarItemGroup {
                Button {
                    Task { await model.startAll() }
                } label: {
                    Label(model.localization[.actionStartAll], systemImage: "play.fill")
                }
                .disabled(model.isStartingAll)

                Button {
                    Task { await model.stopAll() }
                } label: {
                    Label(model.localization[.actionStopAll], systemImage: "stop.fill")
                }
                .disabled(model.isStartingAll)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.localization[.overviewTitle])
                .font(.largeTitle.bold())
            Text(model.localization[.appSubtitle])
                .foregroundStyle(.secondary)
        }
    }

    private var summary: some View {
        HStack(spacing: 14) {
            SummaryTile(
                value: "\(running)/\(total)",
                label: model.localization.format(.overviewRunningCount, running, total),
                symbol: "bolt.horizontal.circle",
                tint: running == total && total > 0 ? .green : .orange
            )
            SummaryTile(
                value: "\(model.brokenIntegrations)",
                label: model.localization[.overviewIntegrations],
                symbol: "link.badge.plus",
                tint: model.brokenIntegrations == 0 ? .green : .red
            )
            SummaryTile(
                value: "\(model.backups.count)",
                label: model.localization[.updatesBackups],
                symbol: "externaldrive.badge.timemachine",
                tint: .blue
            )
        }
    }

    private var problems: [ComponentManifest] {
        model.components.filter {
            let status = model.status(for: $0.componentID)
            return status.state == .crashed
                || status.state == .unavailable
                || status.error != nil
        }
    }

    private var problemsPanel: some View {
        Panel(
            title: model.localization[.overviewNeedsAttention],
            subtitle: model.localization.format(.overviewProblems, problems.count)
        ) {
            VStack(spacing: 8) {
                ForEach(problems) { manifest in
                    let status = model.status(for: manifest.componentID)
                    HStack(alignment: .top, spacing: 10) {
                        StatusDot(state: status.state)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(manifest.displayName).font(.subheadline.weight(.semibold))
                            Text(status.error ?? model.localization[.componentsNoError])
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        Spacer()
                        Button(model.localization[.actionShowLog]) {
                            model.showLog(for: manifest.componentID)
                        }
                        Button(model.localization[.actionRestart]) {
                            Task { await model.restart(manifest.componentID) }
                        }
                    }
                }
            }
        }
    }

    private var componentsPanel: some View {
        Panel(
            title: model.localization[.sidebarComponents],
            subtitle: model.localization[.overviewQuickActions]
        ) {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 280), spacing: 10)],
                spacing: 10
            ) {
                ForEach(model.components) { manifest in
                    ComponentSummaryRow(model: model, manifest: manifest)
                }
            }
        }
    }
}

private struct SummaryTile: View {
    let value: String
    let label: String
    let symbol: String
    let tint: Color

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(tint)
                .frame(width: 34, height: 34)
                .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 2) {
                Text(value)
                    .font(.title3.bold())
                    .monospacedDigit()
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.separator.opacity(0.5), lineWidth: 0.5)
        )
    }
}

private struct ComponentSummaryRow: View {
    @Bindable var model: AppModel
    let manifest: ComponentManifest

    var body: some View {
        let status = model.status(for: manifest.componentID)
        let busy = model.busy.contains(manifest.componentID)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(manifest.displayName).font(.subheadline.weight(.semibold))
                    Text("v\(status.version ?? manifest.version) · \(model.localization[.componentsPort]) \(status.port ?? manifest.defaultPort)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                ComponentStateBadge(state: status.state, localization: model.localization)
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
                Spacer()
                if busy {
                    ProgressView().controlSize(.small)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(12)
        .background(.background, in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(.separator.opacity(0.5), lineWidth: 0.5)
        )
    }
}
