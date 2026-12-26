import AppKit

/// Живая сводка, которую модель передаёт пункту в строке меню: сколько серверов
/// работает из полного списка, сломано ли что-то и идёт ли прямо сейчас
/// запуск или остановка.
struct MenuBarStatus: Equatable {
    var running: Int = 0
    var total: Int = 0
    /// Упавшие или недоступные компоненты — счётчик, который должен быть красным.
    var problems: Int = 0
    /// Прямо сейчас идёт запуск или остановка.
    var busy: Bool = false

    static let empty = MenuBarStatus()
}

/// Присутствие приложения в строке меню: один статус-пункт, чьё меню становится
/// точкой входа, когда приложение работает без иконки в Dock — открыть окно,
/// запустить или остановить все серверы, выйти. В режиме Dock пункт скрыт.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let localization = Localization()

    /// Задаётся моделью приложения: открытие идёт через ту же команду окна
    /// SwiftUI, что и в меню приложения, поэтому второго пути к окну нет.
    var onOpenWindow: (() -> Void)?
    var onStartAll: (() -> Void)?
    var onStopAll: (() -> Void)?

    /// Живой снимок, который читается при открытии меню и после каждого
    /// обновления статуса.
    var stateProvider: () -> MenuBarStatus = { .empty }

    private var status = MenuBarStatus.empty
    /// Пока запуск или остановка в полёте, точка мигает, чтобы невидимое
    /// приложение заметно показывало, что что-то происходит.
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

    /// Применяет свежий снимок: обновляет точку, счётчик работающих серверов и
    /// таймер мигания. Вызывается моделью после каждого обновления статуса.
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

    /// Иконка получает оттенок вместо точки или счётчика: ширина никогда не
    /// меняется, поэтому мигание не заставляет иконку подпрыгивать вбок. Цвет —
    /// это состояние: красный при падении, зелёный когда всё работает, жёлтый в
    /// остальных случаях, а пока идёт запуск или остановка — мигает между этим
    /// цветом и серым.
    ///
    /// Цвет запечён в изображение: `contentTintColor` игнорируется кнопками
    /// строки меню, поэтому глиф рисуется и заливается цветом состояния через
    /// композитинг source-atop.
    private func updateIcon() {
        guard let button = statusItem.button else { return }
        button.image = tintedIcon(currentTint())
        button.title = ""
        button.toolTip = tooltipText()
    }

    private func tintedIcon(_ color: NSColor) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        guard let symbol = NSImage(
            systemSymbolName: "server.rack",
            accessibilityDescription: localization[.appSubtitle]
        )?.withSymbolConfiguration(configuration) else { return NSImage() }
        return NSImage(size: symbol.size, flipped: false) { rect in
            symbol.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }

    private func stateColor() -> NSColor {
        // Пока ничего не известно (каталог не загружен): остаёмся нейтральными
        // вместо заявления о каком-либо состоянии.
        guard status.total > 0 else { return .labelColor }
        if status.problems > 0 { return .systemRed }
        if status.running >= status.total { return .systemGreen }
        return .systemYellow
    }

    private func currentTint() -> NSColor {
        guard status.busy, !blinkOn else { return stateColor() }
        return .disabledControlTextColor
    }

    /// Во всплывающей подсказке живёт счётчик «N из M»: сама иконка остаётся
    /// одним глифом.
    private func tooltipText() -> String {
        let counter = " (\(status.running)/\(status.total))"
        if status.busy {
            return localization[.menuBarStatusStarting] + (status.total > 0 ? counter : "")
        }
        if status.problems > 0 {
            return localization[.menuBarStatusProblems] + (status.total > 0 ? counter : "")
        }
        if status.total > 0, status.running >= status.total {
            return localization[.menuBarStatusAllRunning] + counter
        }
        return localization[.menuBarStatusSomeStopped] + (status.total > 0 ? counter : "")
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

    // MARK: - Действия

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
        // Тот же путь завершения, что и Cmd+Q: серверы останавливаются до выхода приложения.
        NSApp.terminate(nil)
    }
}
