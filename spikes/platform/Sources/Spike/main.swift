import AppKit
import SwiftUI

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

struct PanelView: View {
    let checks: Checks

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Platform test").font(.title3.bold())
            HStack {
                Button("Notification") { Task { await checks.notifications() } }
                Button("Calendar") { Task { await checks.calendar() } }
                Button("Keychain") { checks.keychain() }
                Button("Postgres") { Task { await checks.postgres() } }
            }
            ScrollView {
                Text(checks.lines.joined(separator: "\n"))
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button("Quit") { NSApp.terminate(nil) }
        }
        .padding(16)
        .frame(width: 410, height: 360)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let checks = Checks()
    private var item: NSStatusItem?
    private var panel: KeyPanel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        checks.record("launch", "pid \(ProcessInfo.processInfo.processIdentifier)")
        checks.prepareNotifications()
        Task { await checks.remembered() }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(
            systemSymbolName: "checkmark.square", accessibilityDescription: "Platform test")
        item.button?.imagePosition = .imageLeading
        item.button?.title = "6"
        item.button?.target = self
        item.button?.action = #selector(toggle)
        self.item = item
        let panel = KeyPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(
            rootView: PanelView(checks: checks).background(.regularMaterial))
        self.panel = panel
        if CommandLine.arguments.contains("--postgres-only") {
            Task {
                await checks.postgres()
                NSApp.terminate(nil)
            }
        }
    }

    @objc private func toggle() {
        guard let panel, let button = item?.button, let window = button.window else { return }
        if panel.isVisible {
            panel.orderOut(nil)
            return
        }
        panel.setContentSize(NSSize(width: 410, height: 360))
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        panel.setFrameTopLeftPoint(NSPoint(x: anchor.maxX - 410, y: anchor.minY - 6))
        panel.makeKeyAndOrderFront(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
