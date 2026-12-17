import AppKit

/// Live summary the model hands to the menu-bar item: how many servers run
/// out of the full list, whether something is broken, and whether a
/// start/stop is in flight.
struct MenuBarStatus: Equatable {
    var running: Int = 0
    var total: Int = 0
    /// Crashed or unavailable components — the count that must read red.
    var problems: Int = 0
    /// A start/stop is running right now.
    var busy: Bool = false

    static let empty = MenuBarStatus()
}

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

    /// Live snapshot read when the menu opens and after every status refresh.
    var stateProvider: () -> MenuBarStatus = { .empty }

    private var status = MenuBarStatus.empty
    /// While a start/stop is in flight the dot blinks so the invisible app
    /// visibly shows that something is happening.
    private var blinkOn = true
    private var blinkTimer: Timer?

    var isVisible: Bool {
        get { statusItem.isVisible }
        set {
            statusItem.isVisible = newValue
            updateIcon()
        }
    }

    private var itemOpen: NSMenuItem!
    private var itemStart: NSMenuItem!
    private var itemStop: NSMenuItem!
    private var itemQuit: NSMenuItem!

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        let menu = NSMenu()
        menu.delegate = self
        itemOpen = makeItem(action: #selector(openWindow))
        itemStart = makeItem(action: #selector(startAll))
        itemStop = makeItem(action: #selector(stopAll))
        itemQuit = makeItem(action: #selector(quit))
        menu.addItem(itemOpen)
        menu.addItem(itemStart)
        menu.addItem(itemStop)
        menu.addItem(.separator())
        menu.addItem(itemQuit)
        statusItem.menu = menu
        statusItem.isVisible = false
        refresh()
        updateIcon()
    }

    private func makeItem(action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    /// Applies a fresh snapshot: updates the dot, the running counter and the
    /// blink timer. Called by the model after every status refresh.
    func refresh(_ newStatus: MenuBarStatus? = nil) {
        if let newStatus {
            status = newStatus
        } else {
            status = stateProvider()
        }
        syncBlinking()
        updateIcon()
    }

    private func syncBlinking() {
        guard status.busy else {
            blinkTimer?.invalidate()
            blinkTimer = nil
            blinkOn = true
            return
        }
        guard blinkTimer == nil else { return }
        blinkTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.blinkOn.toggle()
                self.updateIcon()
            }
        }
    }

    private func updateIcon() {
        guard let button = statusItem.button else { return }
        let image = NSImage(
            systemSymbolName: "server.rack",
            accessibilityDescription: localization[.appSubtitle]
        )
        image?.isTemplate = true
        button.image = image
        button.imagePosition = .imageLeading
        button.attributedTitle = indicatorText()
        button.toolTip = tooltipText()
    }

    /// The state dot plus "running/total". Colours: red when any component
    /// crashed, green when everything runs, yellow otherwise; while a start or
    /// stop is in flight the dot blinks.
    private func indicatorText() -> NSAttributedString {
        let text = NSAttributedString()
        guard status.total > 0 else { return text }

        var parts: [NSAttributedString] = []
        if !(status.busy && !blinkOn) {
            parts.append(
                NSAttributedString(
                    string: " ●",
                    attributes: [.foregroundColor: dotColor()]
                )
            )
        }
        parts.append(
            NSAttributedString(
                string: " \(status.running)/\(status.total)",
                attributes: [.foregroundColor: NSColor.secondaryLabelColor]
            )
        )
        let result = NSMutableAttributedString()
        parts.forEach { result.append($0) }
        return result
    }

    private func dotColor() -> NSColor {
        if status.problems > 0 { return .systemRed }
        if status.running >= status.total { return .systemGreen }
        return .systemYellow
    }

    private func tooltipText() -> String {
        if status.busy {
            return localization[.menuBarStatusStarting]
        }
        if status.problems > 0 {
            return localization[.menuBarStatusProblems]
        }
        if status.running >= status.total, status.total > 0 {
            return localization[.menuBarStatusAllRunning]
        }
        return localization[.menuBarStatusSomeStopped]
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        let state = stateProvider()
        itemOpen.title = localization[.menuBarOpenWindow]
        itemStart.title = localization[.actionStartAll]
        itemStart.isEnabled = !state.busy
        itemStop.title = localization[.actionStopAll]
        itemStop.isEnabled = !state.busy
        itemQuit.title = localization[.menuBarQuit]
        refresh(state)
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
