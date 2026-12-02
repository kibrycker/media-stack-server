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
            CommandGroup(after: .appInfo) {
                Button(model.localization[.updatesCheck]) {
                    model.checkForAppUpdateWithSparkle()
                }
                .disabled(!model.canUseSparkleUpdater)
            }

            CommandMenu(model.localization[.menuServer]) {
                Button(model.localization[.actionStartAll]) {
                    Task { await model.startAll() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(model.isStartingAll)

                Button(model.localization[.actionStopAll]) {
                    Task { await model.stopAll() }
                }
                .keyboardShortcut(".", modifiers: [.command, .shift])
                .disabled(model.isStartingAll)

                Divider()

                Button(model.localization[.actionExportDiagnostics]) {
                    Task { await model.exportDiagnostics() }
                }

                Button(model.localization[.actionManualChallenge]) {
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
