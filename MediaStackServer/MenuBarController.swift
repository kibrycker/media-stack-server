import AppKit

/// The menu-bar presence of the app: a single status item whose menu is the
/// entry point when the app runs without a Dock icon — open the window, start
/// or stop every server, quit. In Dock mode the item stays hidden.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let localization = Localization()

    /// Set by the app model: opening goes through the same SwiftUI window
    /// command the app menu uses, so no second window path exists.
    var onOpenWindow: (() -> Void)?
    var onStartAll: (() -> Void)?
    var onStopAll: (() -> Void)?

    /// Live snapshot read when the menu opens: are servers running, is a
    /// start/stop already in flight.
    var stateProvider: () -> (running: Bool, busy: Bool) = { (false, false) }

    private var anyRunning = false

    var isVisible: Bool {
        get { statusItem.isVisible }
        set {
            statusItem.isVisible = newValue
            updateIcon()
        }
    }

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(makeItem(action: #selector(openWindow), tag: 0))
        menu.addItem(makeItem(action: #selector(startAll), tag: 1))
        menu.addItem(makeItem(action: #selector(stopAll), tag: 2))
        menu.addItem(.separator())
        menu.addItem(makeItem(action: #selector(quit), tag: 3))
        statusItem.menu = menu
        statusItem.isVisible = false
        updateIcon()
    }

    private func makeItem(action: Selector, tag: Int) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
        item.target = self
        item.tag = tag
        return item
    }

    /// The running-state indicator. Updated by the model after every status
    /// refresh; the menu itself is rebuilt on open.
    func setRunning(_ running: Bool) {
        guard running != anyRunning else { return }
        anyRunning = running
        updateIcon()
    }

    private func updateIcon() {
        guard let button = statusItem.button else { return }
        let image = NSImage(
            systemSymbolName: "server.rack",
            accessibilityDescription: localization[.appSubtitle]
        )
        image?.isTemplate = true
        button.image = image
        // A filled dot beside the icon shows that servers are up — the app is
        // invisible in the Dock in this mode, so state must live here.
        button.title = anyRunning ? " ●" : ""
        button.imagePosition = .imageLeading
        button.toolTip = localization[.appSubtitle]
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        let state = stateProvider()
        let items = menu.items
        guard items.count >= 4 else { return }
        items[0].title = localization[.menuBarOpenWindow]
        items[1].title = localization[.actionStartAll]
        items[1].isEnabled = !state.busy
        items[2].title = localization[.actionStopAll]
        items[2].isEnabled = !state.busy
        items[3].title = localization[.menuBarQuit]
        anyRunning = state.running
        updateIcon()
    }

    // MARK: - Actions

    @objc private func openWindow() {
        onOpenWindow?()
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func startAll() {
        onStartAll?()
    }

    @objc private func stopAll() {
        onStopAll?()
    }

    @objc private func quit() {
        // The same termination path as Cmd+Q: servers stop before the app exits.
        NSApp.terminate(nil)
    }
}
