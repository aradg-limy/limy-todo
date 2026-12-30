import AppKit
import EventKit
import SwiftUI
import TodoCore

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

struct Paths {
    let home: URL

    init() {
        if let custom = ProcessInfo.processInfo.environment["TODOBAR_HOME"] {
            home = URL(filePath: custom)
        } else {
            home = .applicationSupportDirectory.appending(path: "Todobar")
        }
    }

    var socket: String { home.appending(path: "run/.s.PGSQL.5432").path }
    var lock: String { home.appending(path: "app.lock").path }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model: AppModel
    private var item: NSStatusItem?
    private var panel: KeyPanel?
    private var hotKey: HotKey?
    private var closedAt = Date.distantPast
    private var calendarDelay: Task<Void, Never>?

    init(model: AppModel) {
        self.model = model
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "Todobar"
        item.button?.imagePosition = .imageLeading
        item.button?.target = self
        item.button?.action = #selector(clicked)
        self.item = item

        let panel = KeyPanel(
            contentRect: NSRect(origin: .zero, size: PanelView.size),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: PanelView(model: model))
        panel.delegate = self
        self.panel = panel

        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            if event.keyCode == 53 {
                if !self.model.escape() { self.hide() }
                return nil
            }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if modifiers == .command, event.charactersIgnoringModifiers == "z",
                self.model.undoFromKeyboard() {
                return nil
            }
            return event
        }
        let hotKey = HotKey { [weak self] in self?.toggle() }
        self.hotKey = hotKey
        model.onShortcutChange = { [weak self] in self?.registerShortcut() }
        registerShortcut()

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(woke), name: NSWorkspace.didWakeNotification, object: nil)
        drawBadge()
        model.start()
        if CommandLine.arguments.contains("--snapshot") { return }
        model.calendar.notifier.onOpen = { [weak self] in self?.show() }
        model.calendar.start()
        NotificationCenter.default.addObserver(
            self, selector: #selector(calendarChanged), name: .EKEventStoreChanged, object: nil)
        Task { await model.linear.start() }
        Task { await model.slack.start() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        show()
        return false
    }

    func windowDidResignKey(_ notification: Notification) {
        hide()
    }

    @objc nonisolated private func calendarChanged() {
        Task { @MainActor in
            calendarDelay?.cancel()
            calendarDelay = Task {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                model.calendar.refresh()
            }
        }
    }

    private func registerShortcut() {
        model.hotKeyWorks = hotKey?.register(model.shortcut) ?? false
    }

    @objc private func woke() {
        model.start()
        model.linear.sync()
        model.slack.sync()
        model.calendar.refresh()
    }

    @objc private func clicked() {
        guard Date.now.timeIntervalSince(closedAt) > 0.25 else { return }
        toggle()
    }

    private func drawBadge() {
        withObservationTracking {
            let count = model.badge
            let down = model.isUnavailable || model.linear.needsAttention
                || model.calendar.needsAttention || model.slack.needsAttention
                || model.slack.finder.needsAttention
            let label = "Todos, \(count) open" + (down ? ", needs attention" : "")
            item?.button?.image = NSImage(
                systemSymbolName: down ? "exclamationmark.square" : "checkmark.square",
                accessibilityDescription: label)
            item?.button?.title = count > 0 ? (count > 99 ? "99+" : "\(count)") : ""
            item?.button?.setAccessibilityLabel(label)
        } onChange: { [weak self] in
            Task { @MainActor in self?.drawBadge() }
        }
    }

    private func toggle() {
        if panel?.isVisible == true { hide() } else { show() }
    }

    private func hide() {
        guard let panel, panel.isVisible else { return }
        closedAt = .now
        panel.orderOut(nil)
        model.panelClosed()
    }

    private func show() {
        guard let panel else { return }
        let size = PanelView.size
        let button = item?.button?.window?.frame
        let screen = NSScreen.screens.first { screen in
            button.map { screen.frame.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? false
        }
        let area = (screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let right = screen == nil ? area.maxX - 10 : min(button?.maxX ?? area.maxX, area.maxX - 10)
        panel.setFrame(
            NSRect(
                x: max(area.minX + 10, right - size.width), y: area.maxY - size.height - 6,
                width: size.width, height: size.height), display: true)
        panel.makeKeyAndOrderFront(nil)
        model.focusRequest += 1
        model.start()
    }

    func snapshot(to path: String) {
        guard let view = panel?.contentView,
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { return }
        view.layoutSubtreeIfNeeded()
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(filePath: path))
    }
}

enum Agent {
    static func takeOver() -> Bool {
        let service = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] ?? ""
        let plist = URL.libraryDirectory.appending(path: "LaunchAgents/local.todobar.app.plist").path
        guard service.hasPrefix("application."), FileManager.default.fileExists(atPath: plist)
        else { return false }
        let domain = "gui/\(getuid())"
        let target = domain + "/local.todobar.app"
        if launchctl("print", target) != 0, launchctl("bootstrap", domain, plist) != 0 { return false }
        return launchctl("kickstart", target) == 0
    }

    private static func launchctl(_ arguments: String...) -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }
}

private func editMenu() -> NSMenu {
    let edit = NSMenu(title: "Edit")
    edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
    edit.addItem(.separator())
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    let main = NSMenu()
    for menu in [NSMenu(), edit] {
        let item = NSMenuItem()
        item.submenu = menu
        main.addItem(item)
    }
    return main
}

@main
enum Main {
    private static func saveSlackTokens() {
        guard let user = readLine(), let app = readLine(), user.hasPrefix("xoxp-"), app.hasPrefix("xapp-")
        else {
            print("Expected the user token and the app token, one per line.")
            exit(1)
        }
        Task {
            do {
                try await Vault.keychain().change { $0.slack = SlackTokens(user: user, app: app) }
                print("Saved. If Todobar is running, quit and reopen it to use the new tokens.")
                exit(0)
            } catch {
                print("The tokens couldn't be saved in the Keychain.")
                exit(1)
            }
        }
        dispatchMain()
    }

    static func main() {
        if CommandLine.arguments.contains("--save-slack-tokens") { return saveSlackTokens() }
        if Agent.takeOver() { exit(0) }
        let paths = Paths()
        try? FileManager.default.createDirectory(at: paths.home, withIntermediateDirectories: true)
        let lock = open(paths.lock, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { exit(0) }

        let store = TodoStore(socketPath: paths.socket, database: "todobar")
        let model = AppModel(
            store: store, vault: .keychain(), detector: ClaudeDetector(folder: paths.home.appending(path: "claude")))
        let delegate = AppDelegate(model: model)
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.mainMenu = editMenu()
        if let index = CommandLine.arguments.firstIndex(of: "--snapshot"),
            CommandLine.arguments.count > index + 1 {
            let path = CommandLine.arguments[index + 1]
            app.appearance = NSAppearance(
                named: CommandLine.arguments.contains("--dark") ? .darkAqua : .aqua)
            if CommandLine.arguments.contains("--settings") { model.screen = .settings }
            if CommandLine.arguments.contains("--requests") { model.screen = .requests }
            Task {
                try? await Task.sleep(for: .seconds(4))
                await model.slack.finder.reload()
                model.selected = model.open.first?.id
                try? await Task.sleep(for: .seconds(1))
                delegate.snapshot(to: path)
                app.terminate(nil)
            }
        }
        app.run()
    }
}
