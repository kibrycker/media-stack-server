import SwiftUI

struct ContentView: View {
    @State private var model = AppModel()

    var body: some View {
        Group {
            switch model.state {
            case .loaded(let catalog):
                CatalogOverview(catalog: catalog)
            case .failed(let failure):
                CatalogFailureView(failure: failure) {
                    model.reload()
                }
            }
        }
        .frame(minWidth: 640, minHeight: 420)
        .task {
            if case .loaded(let catalog) = model.state {
                ApplicationRuntime.shared.configure(catalog: catalog)
            }
        }
    }
}

private struct CatalogOverview: View {
    let catalog: ComponentCatalog

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("MediaStack")
                .font(.largeTitle.bold())
            Text("Компонентов в каталоге: \(catalog.components.count)")
                .foregroundStyle(.secondary)

            List(catalog.components) { component in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(component.displayName)
                            .font(.headline)
                        Text("\(component.version) · порт \(component.defaultPort)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(component.license)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
            .listStyle(.inset)
        }
        .padding(24)
    }
}

private struct CatalogFailureView: View {
    let failure: CatalogIssueList
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Манифест компонентов повреждён", systemImage: "exclamationmark.triangle.fill")
                .font(.title2.bold())
                .foregroundStyle(.orange)

            Text("Приложение не запускает серверы, пока каталог не будет исправлен.")
                .foregroundStyle(.secondary)

            ScrollView {
                Text(failure.summary)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))

            Button("Проверить снова", action: retry)
                .keyboardShortcut(.defaultAction)
        }
        .padding(24)
    }
}

#Preview {
    ContentView()
}
