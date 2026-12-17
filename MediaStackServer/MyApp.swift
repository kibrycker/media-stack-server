import AppKit
import SwiftUI

@main
struct MyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @State private var model = AppModel()

    var body: some Scene {
        Window(model.localization[.appName], id: "main") {
            ContentView(model: model)
                .onAppear {
                    // The menu-bar item raises the window through the same
                    // SwiftUI command the Settings menu uses.
                    model.openMainWindow = { openWindow(id: "main") }
                }
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button(model.localization[.updatesCheck]) {
                    model.checkForAppUpdateWithSparkle()
                }
                .disabled(!model.canUseSparkleUpdater)
            }

            CommandGroup(replacing: .appSettings) {
                Button(model.localization[.sidebarSettings]) {
                    model.openSettings()
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                .keyboardShortcut(",", modifiers: .command)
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
    }
}
