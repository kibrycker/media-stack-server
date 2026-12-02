import AppKit
import SwiftUI

struct ContentView: View {
    @Bindable var model: AppModel

    var body: some View {
        Group {
            switch model.state {
            case .loaded:
                mainInterface
            case let .failed(failure):
                CatalogFailureView(failure: failure) {
                    model.reloadCatalog()
                }
            }
        }
        .task { model.configure() }
        .sheet(isPresented: $model.showOnboarding) {
            OnboardingView(model: model)
        }
        .sheet(isPresented: $model.showManualChallenge) {
            ManualChallengeView(model: model)
        }
        .overlay(alignment: .top) {
            if let notice = model.notice {
                NoticeBanner(
                    notice: notice,
                    closeLabel: model.localization[.actionClose]
                ) {
                    model.notice = nil
                }
                .animation(.easeOut(duration: 0.2), value: notice.id)
            }
        }
        .task(id: model.notice?.id) {
            guard let notice = model.notice else { return }
            let delay: Duration = notice.kind == .error ? .seconds(12) : .seconds(5)
            try? await Task.sleep(for: delay)
            if model.notice?.id == notice.id {
                model.notice = nil
            }
        }
    }

    private var mainInterface: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .frame(minWidth: 940, minHeight: 580)
    }

    private var sidebar: some View {
        List(selection: $model.sidebarSelection) {
            ForEach(AppModel.SidebarItem.allCases) { item in
                Label(model.localization[item.key], systemImage: item.systemImage)
                    .tag(item)
            }
            Section {
                SettingsLink {
                    Label(model.localization[.sidebarSettings], systemImage: "gearshape")
                }
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 188, ideal: 210, max: 260)
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(model.runningCount > 0 ? .green : .secondary)
                        .frame(width: 8, height: 8)
                    Text(
                        model.localization.format(
                            .overviewRunningCount,
                            model.runningCount,
                            model.components.count
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                if model.isStartingAll {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch model.sidebarSelection {
        case .overview:
            OverviewView(model: model)
        case .components:
            ComponentsView(model: model)
        case .integrations:
            IntegrationsView(model: model)
        case .updates:
            UpdatesView(model: model)
                .task { model.refreshBackups() }
        case .logs:
            LogsView(model: model)
        }
    }
}

struct CatalogFailureView: View {
    let failure: CatalogIssueList
    let localization = Localization()
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(
                localization[.catalogBrokenTitle],
                systemImage: "exclamationmark.triangle.fill"
            )
            .font(.title2.bold())
            .foregroundStyle(.orange)

            Text(localization[.catalogBrokenBody])
                .foregroundStyle(.secondary)

            ScrollView {
                Text(failure.summary)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))

            HStack {
                Button(localization[.catalogCheckAgain], action: retry)
                    .keyboardShortcut(.defaultAction)
                Button(localization[.genericCopy]) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(failure.summary, forType: .string)
                }
            }
        }
        .padding(28)
        .frame(minWidth: 640, minHeight: 420)
    }
}

#Preview {
    ContentView(model: AppModel())
}
