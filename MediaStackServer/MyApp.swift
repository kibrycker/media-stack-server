import AppKit
import SwiftUI

@main
struct MyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @State private var model = AppModel()

    var body: some Scene {
        // Подключается один раз при построении сцен, потому что в режиме
        // menu-bar при запуске не появляется ни одно представление: пункту в трее
        // всё равно нужен способ поднять окно, а конфигурация (и, следовательно,
        // автозапуск компонентов) не должна зависеть от появления окна.
        let _ = prepareLaunch()

        Window(model.localization[.appName], id: "main") {
            ContentView(model: model)
                .onAppear {
                    // Пункт в трее поднимает окно через ту же команду
                    // SwiftUI, которую использует меню Settings.
                    model.openMainWindow = {
                        appDelegate.revealMainWindow()
                        openWindow(id: "main")
                    }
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

    private func prepareLaunch() {
        model.openMainWindow = {
            appDelegate.revealMainWindow()
            openWindow(id: "main")
        }
        // Конфигурация обычно висит на .task у ContentView; при подавленном
        // окне при запуске так ничего и не выполнится, поэтому запускаем её
        // здесь. Она идемпотентна — более поздний вызов .task ничего не делает.
        DispatchQueue.main.async {
            model.configure()
        }
    }
}
