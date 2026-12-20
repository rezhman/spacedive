import AppKit

/// Mouse, keyboard and app control. All points are global top-left points.
@MainActor
final class Computer {
    /// Stamped on every event we post, so the Esc-to-stop monitor can tell the
    /// model pressing Esc from the user pressing it.
    nonisolated static let eventTag: Int64 = 0x5D1E

    private(set) var mousePath = MousePath()
    weak var overlay: Overlay?
    private let source = CGEventSource(stateID: .privateState)
    private var isHoldingMouse = false
    private var heldKeys: [String] = []

    private var heldFlags: CGEventFlags {
        heldKeys.reduce(into: CGEventFlags()) { flags, name in
            if let modifier = Keys.modifiers[name] { flags.insert(modifier.flag) }
        }
    }

    // MARK: Mouse

    /// Glides, so the user can follow it and hover effects get their events.
    func move(to target: CGPoint) async throws {
        let start = Screen.pointer
        let distance = hypot(target.x - start.x, target.y - start.y)
        guard distance > 0 else { return }
        let motion = CursorMotion(distance)
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let duration = reduced && !isHoldingMouse ? min(0.12, motion.duration) : motion.duration
        let trail = distance >= 200 && !reduced ? GenieTrail(from: start, to: target, motion: motion) : nil
        defer {
            overlay?.trackMovement(nil)
            trail?.finish()
        }
        let began = ProcessInfo.processInfo.systemUptime
        var progress = 0.0
        while progress < 1 {
            try Task.checkCancellation()
            progress = duration > 0 ? min(1, (ProcessInfo.processInfo.systemUptime - began) / duration) : 1
            let eased = motion.fraction(progress)
            let point = CGPoint(x: start.x + (target.x - start.x) * eased, y: start.y + (target.y - start.y) * eased)
            let location = progress < 1 ? point : target
            postMouse(isHoldingMouse ? .leftMouseDragged : .mouseMoved, at: location, button: .left)
            overlay?.trackMovement(location)
            trail?.update(progress)
            if progress < 1 { try await pause(0.008) }
        }
    }

    func click(at point: CGPoint, button: CGMouseButton = .left, count: Int = 1) async throws {
        for n in 1...count {
            try Task.checkCancellation()
            postMouse(Self.downType(button), at: point, button: button, clicks: n)
            await hold(0.025)
            postMouse(Self.upType(button), at: point, button: button, clicks: n)
            if n < count { try await pause(0.06) }
        }
    }

    func mouseDown(at point: CGPoint) {
        postMouse(.leftMouseDown, at: point, button: .left)
        isHoldingMouse = true
    }

    func mouseUp(at point: CGPoint) {
        isHoldingMouse = false
        postMouse(.leftMouseUp, at: point, button: .left)
    }

    func scroll(dx: Int, dy: Int) async throws {
        let steps = max(1, min(30, max(abs(dx), abs(dy)) / 60))
        var sent = (x: 0, y: 0)
        for step in 1...steps {
            try Task.checkCancellation()
            let x = dx * step / steps, y = dy * step / steps
            // Positive wheel values move the content down/right, hence the minus.
            let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                wheel1: Int32(-(y - sent.y)), wheel2: Int32(-(x - sent.x)), wheel3: 0)
            post(event, flags: heldFlags)
            sent = (x, y)
            try await pause(0.012)
        }
    }

    private static func downType(_ b: CGMouseButton) -> CGEventType { b == .left ? .leftMouseDown : b == .right ? .rightMouseDown : .otherMouseDown }
    private static func upType(_ b: CGMouseButton) -> CGEventType { b == .left ? .leftMouseUp : b == .right ? .rightMouseUp : .otherMouseUp }

    private func postMouse(_ type: CGEventType, at point: CGPoint, button: CGMouseButton, clicks: Int = 1) {
        mousePath.record(point, at: ProcessInfo.processInfo.systemUptime)
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        if type != .mouseMoved { event?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks)) }
        post(event, flags: heldFlags)
    }

    // MARK: Keyboard

    func press(_ text: String, times: Int = 1) async throws {
        let combo = try Keys.parse(text)
        for _ in 0..<max(1, min(times, 50)) {
            try Task.checkCancellation()
            await tap(combo)
            try await pause(0.02)
        }
    }

    private func tap(_ combo: Keys.Combo) async {
        var flags = heldFlags
        for name in combo.modifiers {
            flags.insert(Keys.modifiers[name]!.flag)
            postKey(Keys.modifiers[name]!.code, down: true, flags: flags)
        }
        if let key = combo.key {
            postKey(Keys.codes[key]!, down: true, flags: flags)
            await hold(0.015)
            postKey(Keys.codes[key]!, down: false, flags: flags)
        }
        for name in combo.modifiers.reversed() {
            flags.remove(Keys.modifiers[name]!.flag)
            postKey(Keys.modifiers[name]!.code, down: false, flags: flags.union(heldFlags))
        }
    }

    func keyDown(_ text: String) throws {
        let combo = try Keys.parse(text)
        for name in combo.modifiers + [combo.key].compactMap({ $0 }) where !heldKeys.contains(name) {
            heldKeys.append(name)
            postKey(Self.code(name), down: true, flags: heldFlags)
        }
    }

    func keyUp(_ text: String) throws {
        let combo = try Keys.parse(text)
        for name in combo.modifiers + [combo.key].compactMap({ $0 }) {
            heldKeys.removeAll { $0 == name }
            postKey(Self.code(name), down: false, flags: heldFlags)
        }
    }

    private static func code(_ name: String) -> CGKeyCode { Keys.modifiers[name]?.code ?? Keys.codes[name]! }

    func type(_ text: String) async throws {
        // Typed line breaks would submit chat boxes and search fields halfway
        // through, so multi-line text goes in as one paste.
        if text.contains(where: \.isNewline) { return try await paste(text) }
        for character in text {
            try Task.checkCancellation()
            // One real key press per character: apps that read keys rather than text,
            // like Calculator, only see the first character of anything longer.
            let stroke = Keys.stroke(for: character)
            let units = Array(String(character).utf16)
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: stroke?.code ?? 0, keyDown: down)
                event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                post(event, flags: stroke?.shift == true ? .maskShift : [])
            }
            try await pause(0.005)
        }
    }

    private func paste(_ text: String) async throws {
        let board = NSPasteboard.general
        let saved = (board.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        board.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        // Asks clipboard managers not to record it.
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        board.writeObjects([item])
        let ours = board.changeCount
        await tap(Keys.Combo(modifiers: ["cmd"], key: "v"))

        // Give the app time to read it, then put the user's clipboard back,
        // even if this action is cancelled meanwhile.
        try? await pause(0.6)
        guard board.changeCount == ours else { return }
        board.clearContents()
        board.writeObjects(saved.map { entries in
            let restored = NSPasteboardItem()
            for (type, data) in entries { restored.setData(data, forType: type) }
            return restored
        })
        try Task.checkCancellation()
    }

    private func postKey(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) {
        post(CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down), flags: flags.union(Keys.hardwareFlags(for: code)))
    }

    /// Keys that aren't on the key map: volume, brightness, playback.
    static let systemKeys: [String: Int] = [
        "volume_up": 0, "volume_down": 1, "mute": 7, "brightness_up": 2, "brightness_down": 3,
        "play_pause": 16, "next_track": 17, "previous_track": 18,
    ]

    func pressSystemKey(_ name: String, times: Int) async throws {
        guard let key = Self.systemKeys[name] else { throw ActionError("Unknown key \"\(name)\"") }
        for _ in 0..<max(1, min(times, 16)) {
            try Task.checkCancellation()
            for state in [0xA, 0xB] { // down, up
                let event = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: .init(rawValue: UInt(state << 8)),
                                               timestamp: 0, windowNumber: 0, context: nil, subtype: 8, data1: key << 16 | state << 8, data2: -1)
                post(event?.cgEvent, flags: CGEventFlags(rawValue: UInt64(state << 8)))
            }
            try await pause(0.06)
        }
    }

    private func post(_ event: CGEvent?, flags: CGEventFlags) {
        event?.flags = flags
        event?.setIntegerValueField(.eventSourceUserData, value: Self.eventTag)
        event?.post(tap: .cghidEventTap)
    }

    /// Lets go of anything still held, so a stopped task can't leave Cmd or the mouse stuck.
    func releaseAll() {
        if isHoldingMouse { mouseUp(at: Screen.pointer) }
        while let name = heldKeys.popLast() { postKey(Self.code(name), down: false, flags: heldFlags) }
    }

    // MARK: Desktop

    /// Goes to the desktop from anywhere and moves what covers it out of the way. Returns what
    /// is still in front of it.
    func showDesktop() async throws -> [String] {
        let display = CGDisplayBounds(Screen.displayUnderPointer())
        // Hiding the front app can hand over to a full screen one, in another Space.
        for _ in 0..<2 {
            try await goToDesktopSpace(on: display)
            let covering = Desktop.appsInFront(on: display)
            if covering.isEmpty { break }
            for app in covering {
                // Finder draws the desktop itself, so only its windows may go.
                if app == Desktop.finder { UIElements.minimizeWindows(pid: app.processIdentifier) } else { app.hide() }
            }
            for _ in 0..<6 where !Desktop.appsInFront(on: display).isEmpty { try await pause(0.1) }
        }
        guard Desktop.isShowing(on: display) else { throw ActionError("Another Space came back to the front. Try once more.") }
        return Desktop.appsInFront(on: display).compactMap(\.localizedName)
    }

    /// A full screen app has a Space of its own, where there is no desktop. Walks left and then
    /// right, because macOS has no shortcut that goes to it directly.
    private func goToDesktopSpace(on display: CGRect) async throws {
        var direction = "left"
        for _ in 0..<24 {
            if Desktop.isShowing(on: display) { return }
            let before = Desktop.windowNumbers()
            try await press("ctrl+" + direction)
            var moved = false
            for _ in 0..<12 where !moved {
                try await pause(0.1)
                moved = Desktop.windowNumbers() != before
            }
            if moved {
                try await pause(0.5) // the slide
            } else if direction == "left" {
                direction = "right"
            } else {
                break
            }
        }
        guard !Desktop.isShowing(on: display) else { return }
        throw ActionError("Couldn't get to the desktop. Leave full screen with ctrl+cmd+f and try again.")
    }

    // MARK: Apps and links

    func openURL(_ text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasScheme = trimmed.range(of: "^[A-Za-z][A-Za-z0-9+.-]*://", options: .regularExpression) != nil
        let full = hasScheme ? trimmed : "https://" + trimmed
        guard let url = URL(string: full), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host?.isEmpty == false
        else { throw ActionError("Only http and https links can be opened") }
        guard NSWorkspace.shared.open(url) else { throw ActionError("Couldn't open \(full)") }
        return "Opened \(full) in the default browser"
    }

    func openApp(_ name: String) async throws -> String {
        guard let url = Self.findApp(name) else { throw ActionError("No app called \"\(name)\" is installed") }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        return "Opened \(url.deletingPathExtension().lastPathComponent)"
    }

    /// Exact name first, then the shortest installed name containing it ("chrome" finds Google
    /// Chrome). Spaces don't count, because speech turns WhatsApp into "Whats App".
    static func findApp(_ name: String) -> URL? {
        func plain(_ name: String) -> String { name.lowercased().filter { $0.isLetter || $0.isNumber } }
        let wanted = plain(name.replacingOccurrences(of: ".app", with: ""))
        guard !wanted.isEmpty else { return nil }
        let folders = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
                       "/System/Library/CoreServices", "/System/Volumes/Preboot/Cryptexes/App/System/Applications",
                       NSHomeDirectory() + "/Applications"]
        let apps = folders.flatMap { folder in
            (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil)) ?? []
        }.filter { $0.pathExtension == "app" }
        func title(_ url: URL) -> String { plain(url.deletingPathExtension().lastPathComponent) }
        return apps.first { title($0) == wanted }
            ?? apps.filter { title($0).contains(wanted) }.min { title($0).count < title($1).count }
    }

    func pause(_ seconds: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// Between down and up. When the task is stopped this only gets shorter, so the up always
    /// follows and nothing is left stuck.
    private func hold(_ seconds: Double) async { try? await pause(seconds) }
}
