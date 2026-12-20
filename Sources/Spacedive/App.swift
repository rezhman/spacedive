import AppKit
import Combine

@main
enum Main {
    @MainActor static func main() {
        let delegate = AppDelegate()
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let agent = Agent()
    private let setup = SetupWindow()
    private let panel = MenuPanel()
    private let bar = CommandBar()
    private var hotKey: HotKey?
    private var statusItem: NSStatusItem?
    private var settingUp = false
    private var phaseWatcher: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.editMenu()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Self.menuBarIcon()
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        item.button?.sendAction(on: [.leftMouseDown, .rightMouseDown])
        statusItem = item

        // Dimmed while no call is up.
        phaseWatcher = agent.$phase.sink { [weak item] phase in item?.button?.appearsDisabled = phase != .ready }

        hotKey = HotKey { [weak self] in MainActor.assumeIsolated { self?.toggleBar() } }
        agent.onKeyRejected = { [weak self] reason in self?.askForKey(error: reason) }
        // An open text box has the keyboard and would get what Juno types.
        agent.onTask = { [weak self] in self?.bar.close() }
        begin()
    }

    /// Opening the app again while it runs: finish setup, or show the panel.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if agent.phase == .off { begin() } else if !panel.isOpen { togglePanel() }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) { agent.stop() }

    /// Key, then permissions, then just the cursor.
    private func begin() {
        guard Settings.configured else { return askForKey() }
        guard Permissions.allGranted else { return askForPermissions() }
        setup.close()
        agent.start(announce: settingUp)
        settingUp = false
    }

    private func askForKey(error: String? = nil, speech: Transcriber? = nil) {
        settingUp = true
        bar.close()
        setup.show(APIKeyView(initialError: error, speech: speech ?? Settings.transcriber) { [weak self] in self?.begin() })
    }

    private func askForPermissions() {
        settingUp = true
        setup.show(PermissionsView { [weak self] in self?.begin() })
    }

    static func relaunch() {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    // MARK: Text box

    private func toggleBar() {
        guard !bar.isOpen else { return bar.close() }
        guard Settings.configured, Permissions.allGranted else { return begin() }
        panel.close()
        agent.pauseForTyping()
        bar.open(CommandBarView(agent: agent, connect: { [weak self] in self?.agent.start() }, submit: { [weak self] text in
            // Closed first, so the keyboard is back with the front app before anything is typed there.
            self?.bar.close()
            self?.agent.submit(text)
        }, toggleMic: { [weak self] in
            guard let self else { return }
            self.agent.setQuiet(!self.agent.quiet)
        }, close: { [weak self] in self?.bar.close() }))
    }

    // MARK: Menu bar

    @objc private func togglePanel() {
        guard !panel.isOpen, let button = statusItem?.button else { return panel.close() }
        bar.close()
        func closing(_ action: @escaping () -> Void) -> () -> Void {
            { [weak self] in self?.panel.close(); action() }
        }
        panel.open(PanelView(agent: agent,
                             changeKey: closing { [weak self] in self?.askForKey() },
                             changeSpeech: { [weak self] speech in
                                 self?.panel.close()
                                 self?.askForKey(speech: speech)
                             },
                             fixPermissions: closing { [weak self] in self?.askForPermissions() },
                             connect: { [weak self] in
                                 // Setup opens its own window; the panel would sit on top of it.
                                 if !Settings.configured || !Permissions.allGranted { self?.panel.close() }
                                 self?.begin()
                             },
                             type: { [weak self] in self?.toggleBar() }),
                   below: button)
    }

    /// The pointer with a small wake behind it, as a template so macOS tints it.
    static func menuBarIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.addPath(PointerShape().path(in: CGRect(x: 2, y: 2, width: 11, height: 11)).cgPath)
            context.fillPath()
            context.setLineCap(.round)
            context.setLineWidth(1.5)
            for (from, to) in [(CGPoint(x: 11.2, y: 11.2), CGPoint(x: 15.6, y: 15.6)), (CGPoint(x: 14.2, y: 9.6), CGPoint(x: 16, y: 11.4)), (CGPoint(x: 9.6, y: 14.2), CGPoint(x: 11.4, y: 16))] {
                context.move(to: from)
                context.addLine(to: to)
            }
            context.strokePath()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Spacedive"
        return image
    }

    /// Never visible, but without it Cmd+V does nothing in the key field.
    private static func editMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let main = NSMenu()
        main.addItem(NSMenuItem())
        let holder = NSMenuItem()
        holder.submenu = edit
        main.addItem(holder)
        return main
    }
}
