import SwiftUI

@main
struct MyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
        .commands {
            CommandMenu("Сервер") {
                Button("Запустить всё") {
                    Task { await model.startAll() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(model.isStartingAll)

                Button("Остановить всё") {
                    Task { await model.stopAll() }
                }
                .keyboardShortcut(".", modifiers: [.command, .shift])
                .disabled(model.isStartingAll)

                Divider()

                Button("Экспорт диагностики") {
                    Task { await model.exportDiagnostics() }
                }

                Button("Ручное прохождение Cloudflare") {
                    model.manualChallengeURL = ""
                    model.showManualChallenge = true
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])
            }
        }

        Settings {
            SettingsView(model: model)
                .frame(minWidth: 660, minHeight: 540)
        }
    }
}
