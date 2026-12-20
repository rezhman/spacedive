import AppKit
import ApplicationServices

/// What Gemini can do on this Mac: the declarations it sees, and the code behind them.
@MainActor
final class Toolbox {
    let computer = Computer()
    private let overlay: Overlay
    /// Display area of the screenshot the model is looking at; its coordinates refer to this.
    var bounds = CGDisplayBounds(CGMainDisplayID())
    /// The screen right before the running action.
    private var before: [UInt8]?
    /// What was typed last and where, to tell whether a message has left its box.
    private var typed: (text: String, field: AXUIElement)?

    init(overlay: Overlay) {
        self.overlay = overlay
        computer.overlay = overlay
    }

    // MARK: Declarations

    private static func number(_ text: String) -> [String: Any] { ["type": "NUMBER", "description": text] }
    private static func string(_ text: String) -> [String: Any] { ["type": "STRING", "description": text] }
    private static func flag(_ text: String) -> [String: Any] { ["type": "BOOLEAN", "description": text] }
    private static let x: [String: Any] = ["type": "NUMBER"]
    private static let y = x

    private static func tool(_ name: String, _ description: String, _ properties: [String: Any] = [:], required: [String] = []) -> [String: Any] {
        // BLOCKING: each step depends on seeing the result of the one before.
        var declaration: [String: Any] = ["name": name, "description": description, "behavior": "BLOCKING"]
        if !properties.isEmpty {
            var schema: [String: Any] = ["type": "OBJECT", "properties": properties]
            if !required.isEmpty { schema["required"] = required }
            declaration["parameters"] = schema
        }
        return declaration
    }

    /// Handled by the agent, which owns the connection.
    static let endCall = "end_call"
    /// These only look or point and leave the mouse and keyboard alone.
    static let handsOff: Set<String> = ["highlight", "look_again", "save_screenshot", "wait", endCall]
    /// After these the screen is the same, so another picture of it would only cost time and tokens.
    static let changesNothing: Set<String> = ["highlight", "save_screenshot", "key_down", "key_up", endCall]

    /// Sent along with the prompt on every turn and tool step, hence the short wording.
    static let functions: [[String: Any]] = [
        tool("click", "Left click.", ["x": x, "y": y], required: ["x", "y"]),
        tool("double_click", "Double click. Use to open files in Finder or select a word.", ["x": x, "y": y], required: ["x", "y"]),
        tool("triple_click", "Triple click. Use to select a line or paragraph.", ["x": x, "y": y], required: ["x", "y"]),
        tool("right_click", "Right click. Use for context menus.", ["x": x, "y": y], required: ["x", "y"]),
        tool("middle_click", "Middle click. Use to open a link in a new tab.", ["x": x, "y": y], required: ["x", "y"]),
        tool("move", "Move the pointer. Use to reveal hover controls.", ["x": x, "y": y], required: ["x", "y"]),
        tool("mouse_down", "Press and hold the left button.", ["x": x, "y": y]),
        tool("mouse_up", "Release the left button.", ["x": x, "y": y]),
        tool("drag_and_drop", "Drag from x, y to the destination.", [
            "x": x, "y": y, "destination_x": x, "destination_y": y,
        ], required: ["x", "y", "destination_x", "destination_y"]),
        tool("scroll", "Scroll the area under x, y.", [
            "x": x, "y": y,
            "direction": ["type": "STRING", "enum": ["up", "down", "left", "right"]] as [String: Any],
            "amount": number("Points, default 500, about half a screen"),
        ], required: ["direction"]),
        tool("type", "Type text into the focused field. With x and y it clicks there first.", [
            "text": string("Exactly the text to type"), "x": x, "y": y,
            "clear_first": flag("Replace what the field contains"),
            "press_enter": flag("Press Return after. Submits forms and sends messages."),
        ], required: ["text"]),
        tool("press_key", "Press one key: enter, tab, escape, backspace, arrows, f5...", [
            "key": string("Key name"), "times": number("Default 1"),
        ], required: ["key"]),
        tool("hotkey", "Press a macOS shortcut. ctrl+left and ctrl+right move between Spaces and full screen apps.", ["keys": string("Like cmd+c or cmd+shift+t")], required: ["keys"]),
        tool("system_key", "Volume, brightness and playback.", [
            "key": ["type": "STRING", "enum": Computer.systemKeys.keys.sorted()] as [String: Any], "times": number("Default 1"),
        ], required: ["key"]),
        tool("key_down", "Hold a key until key_up. Use for shift-clicking several items.", ["key": string("Key name")], required: ["key"]),
        tool("key_up", "Release a held key.", ["key": string("Key name")], required: ["key"]),
        tool("wait", "Wait. Use when the screen is still loading.", ["seconds": number("0.5 to 10")], required: ["seconds"]),
        tool("look_again", "See the screen again without acting. Use when it may have changed by itself.", [
            "display": number("Number of the display to switch to, from 1"),
        ]),
        tool("save_screenshot", "Save a screenshot as a file for the user, cropped to one part of the screen if you give its edges. Use when they ask for a screenshot.", [
            "left": x, "top": y, "right": x, "bottom": y,
        ]),
        tool("open_app", "Open a Mac app or bring it to the front.", ["name": string("App name")], required: ["name"]),
        tool("show_desktop", "Go to the Mac's desktop, from full screen apps too. Use when the user wants to go back to the desktop. Closes nothing."),
        tool("navigate", "Open a web address in the default browser.", ["url": string("http or https address")], required: ["url"]),
        tool("go_back", "Back, in a browser or Finder."),
        tool("go_forward", "Forward, in a browser or Finder."),
        tool("highlight", "Draw a box on screen without clicking. Use when the user asks where something is or how to do it themselves.", [
            "x": number("Center"), "y": number("Center"), "width": x, "height": y, "label": string("A few words"),
        ], required: ["x", "y"]),
        tool(endCall, "Hang up this call. Use when the user says goodbye or asks you to disconnect or stop listening."),
    ]

    static let declarations: [[String: Any]] = [["googleSearch": [String: Any]()], ["functionDeclarations": functions]]

    // MARK: Execution

    /// Runs one call and waits for the screen to react. Throws with a message meant for the
    /// model to read.
    func run(_ call: ToolCall) async throws -> [String: Any] {
        guard AXIsProcessTrusted() else {
            throw ActionError("Spacedive lacks the Accessibility permission. Ask the user to turn it on in System Settings > Privacy & Security > Accessibility.")
        }
        overlay.hideHighlight()
        before = nil
        let result = try await perform(call)
        try await settle(after: call)
        return ["result": result]
    }

    private func perform(_ call: ToolCall) async throws -> String {
        let args = call.args
        switch call.name {
        case "click": try await click(args)
        case "double_click": try await click(args, count: 2)
        case "triple_click": try await click(args, count: 3)
        case "right_click": try await click(args, button: .right)
        case "middle_click": try await click(args, button: .center)
        case "move":
            let target = try point(args)
            await look()
            try await computer.move(to: target)
        case "mouse_down": computer.mouseDown(at: try await reach(args))
        case "mouse_up": computer.mouseUp(at: try await reach(args))
        case "drag_and_drop": try await drag(args)
        case "scroll": try await scroll(args)
        case "type": try await type(args)
        case "press_key": try await press(try text(args, "key"), times: number(args, "times"))
        case "hotkey": try await press(try text(args, "keys"))
        case "system_key":
            await look()
            try await computer.pressSystemKey(try text(args, "key"), times: Int(clamped: number(args, "times") ?? 1))
        case "key_down": try computer.keyDown(try text(args, "key"))
        case "key_up": try computer.keyUp(try text(args, "key"))
        case "wait": try await computer.pause(min(max(number(args, "seconds") ?? 1, 0.5), 10))
        case "look_again": return try switchDisplay(number(args, "display"))
        case "save_screenshot": return try await saveScreenshot(args)
        case "open_app":
            let name = try text(args, "name")
            await look()
            return try await computer.openApp(name)
        case "show_desktop":
            await look()
            let left = try await computer.showDesktop()
            return left.isEmpty ? "The desktop is showing" : "On the desktop, but still in front of it: \(left.joined(separator: ", "))"
        case "navigate":
            let address = try text(args, "url")
            await look()
            return try computer.openURL(address)
        case "go_back": try await press("cmd+[")
        case "go_forward": try await press("cmd+]")
        case "highlight": try highlight(args)
        default: throw ActionError("There is no tool called \(call.name)")
        }
        return "done"
    }

    // MARK: Waiting for the screen

    /// Comes right before the event that does something, so that hovering and typing on the way
    /// there don't pass for the reaction to it. Takes about 60 ms.
    private func look() async { before = await Screen.glimpse() }

    /// Returns once the screen has reacted and come to rest, or at the limit.
    private func settle(after call: ToolCall) async throws {
        let (quiet, limit) = Self.settling(after: call)
        guard limit > 0 else { return }
        guard let before else { return try await computer.pause(limit) }
        var settling = Settling(quiet: quiet, limit: limit, before: before)
        let start = Date()
        while true {
            try await computer.pause(0.03)
            let picture = await Screen.glimpse()
            let time = Date().timeIntervalSince(start)
            if picture.map({ settling.isDone($0, at: time) }) ?? (time >= limit) { return }
        }
    }

    /// How long the screen has to hold still after an action, and the longest to wait for it.
    static func settling(after call: ToolCall) -> (quiet: Double, limit: Double) {
        let key = (call.args["key"] ?? call.args["keys"]) as? String
        let pressesReturn = call.args["press_enter"] as? Bool == true || key.flatMap { try? Keys.parse($0).key } == "enter"
        switch call.name {
        case "wait", "look_again", "save_screenshot", "highlight", "key_down", "key_up": return (0, 0)
        // Suggestions close at once, the page they lead to takes longer.
        case "press_key" where pressesReturn, "hotkey" where pressesReturn, "type" where pressesReturn: return (0.4, 1.5)
        // Both show something early and the real thing a moment later.
        case "open_app", "navigate": return (0.5, 1.8)
        case "go_back", "go_forward": return (0.35, 1.2)
        case "click", "double_click", "press_key", "hotkey", "type": return (0.2, 0.7)
        default: return (0.15, 0.35)
        }
    }

    /// The screen after a call, as a picture and in words: the front app and window, the focused
    /// field, whether typed text landed there, and the controls with their exact positions.
    func observe(after call: ToolCall) async throws -> (frame: Frame, facts: [String: Any]) {
        let display = Screen.displayUnderPointer()
        bounds = CGDisplayBounds(display)
        async let picture = Screen.capture(display)

        // With every window out of the way some hidden app can still count as the front one.
        let desktop = Desktop.isClear(on: bounds)
        guard let app = desktop ? Desktop.finder : NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else {
            return (try await picture, [:])
        }
        let pid = app.processIdentifier, area = bounds
        let typing = call.name == "type" ? call.args["text"] as? String : nil
        let earlier = call.name == "type" ? nil : typed
        var (focus, elements, isStillThere) = await Task.detached {
            (UIElements.focus(pid: pid, lookingFor: typing), UIElements.read(pid: pid, in: area),
             earlier.flatMap { UIElements.field($0.field, contains: $0.text) })
        }.value
        let frame = try await picture
        if elements.filter({ $0.role != "MenuBarItem" }).count < 8 { elements += await Task.detached { frame.readText() }.value }

        if let typing {
            typed = focus.containsText == true ? focus.element.map { (typing, $0) } : nil
        } else if isStillThere != true {
            typed = nil
        }
        // Return usually clears or leaves the field. Only text that stayed says something.
        if call.args["press_enter"] as? Bool == true { (isStillThere, focus.containsText) = (typed == nil ? nil : true, nil) }

        var facts: [String: Any] = ["app": app.localizedName ?? "unknown", "focused": focus.field ?? "nothing",
                                    "elements": elements.map(\.line)]
        facts["window"] = desktop ? "none, the desktop is showing" : focus.window
        facts["typed_text_is_in_focused_field"] = focus.containsText
        facts["typed_text_still_in_field"] = isStillThere
        return (frame, facts)
    }

    // MARK: Actions

    /// Moves to the point in the arguments, if there is one, and looks at the screen.
    private func reach(_ args: [String: Any]) async throws -> CGPoint {
        let target = optionalPoint(args)
        if let target { try await computer.move(to: target) }
        await look()
        return target ?? Screen.pointer
    }

    private func click(_ args: [String: Any], button: CGMouseButton = .left, count: Int = 1) async throws {
        _ = try point(args)
        try await computer.click(at: try await reach(args), button: button, count: count)
    }

    private func press(_ keys: String, times: Double? = nil) async throws {
        await look()
        try await computer.press(keys, times: Int(clamped: times ?? 1))
    }

    private func drag(_ args: [String: Any]) async throws {
        let start = try point(args), end = try point(args, "destination_x", "destination_y")
        try await computer.move(to: start)
        computer.mouseDown(at: start)
        try await computer.pause(0.15)
        try await computer.move(to: end)
        await look()
        computer.mouseUp(at: end)
    }

    private func scroll(_ args: [String: Any]) async throws {
        let amount = Int(clamped: min(max(number(args, "amount") ?? 500, 20), 5000))
        let (dx, dy): (Int, Int)
        switch try text(args, "direction") {
        case "up": (dx, dy) = (0, -amount)
        case "down": (dx, dy) = (0, amount)
        case "left": (dx, dy) = (-amount, 0)
        case "right": (dx, dy) = (amount, 0)
        case let other: throw ActionError("Unknown direction \(other)")
        }
        _ = try await reach(args)
        try await computer.scroll(dx: dx, dy: dy)
    }

    private func type(_ args: [String: Any]) async throws {
        let value = try text(args, "text")
        if optionalPoint(args) != nil {
            try await click(args)
            try await computer.pause(0.15)
        }
        if args["clear_first"] as? Bool == true {
            try await computer.press("cmd+a")
            try await computer.press("backspace")
        }
        guard args["press_enter"] as? Bool == true else {
            await look()
            return try await computer.type(value)
        }
        try await computer.type(value)
        try await computer.pause(0.1)
        try await press("enter")
    }

    /// Screenshots follow the pointer, so switching display means moving it there.
    private func switchDisplay(_ number: Double?) throws -> String {
        let displays = Screen.displays()
        if let number {
            let index = Int(clamped: number)
            guard displays.indices.contains(index - 1) else { throw ActionError("There are \(displays.count) displays, numbered from 1") }
            let area = CGDisplayBounds(displays[index - 1])
            CGWarpMouseCursorPosition(CGPoint(x: area.midX, y: area.midY))
        }
        let current = (displays.firstIndex(of: Screen.displayUnderPointer()) ?? 0) + 1
        return "Showing display \(current) of \(displays.count)"
    }

    /// Where and how macOS would save it.
    private func saveScreenshot(_ args: [String: Any]) async throws -> String {
        var area = bounds
        if !Set(args.keys).isDisjoint(with: ["left", "top", "right", "bottom"]) {
            let from = try place(args, "left", "top"), to = try place(args, "right", "bottom")
            guard to.x - from.x >= 8, to.y - from.y >= 8 else { throw ActionError("That area is empty. Give left, top, right and bottom.") }
            area = CGRect(x: from.x, y: from.y, width: to.x - from.x, height: to.y - from.y)
        }
        let display = Screen.displays().first { CGDisplayBounds($0) == bounds } ?? Screen.displayUnderPointer()
        let image = try await Screen.still(of: display, area: area)

        let chosen = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location") ?? ""
        let path = (chosen as NSString).expandingTildeInPath
        let folder = URL(fileURLWithPath: path.hasPrefix("/") && FileManager.default.fileExists(atPath: path) ? path : NSHomeDirectory() + "/Desktop")
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US_POSIX")
        time.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let file = folder.appendingPathComponent("Screenshot \(time.string(from: Date())).png")
        try await Task.detached {
            try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: file, options: .withoutOverwriting)
        }.value
        return "Saved as \(file.lastPathComponent) in the folder \(folder.lastPathComponent)"
    }

    private func highlight(_ args: [String: Any]) throws {
        let center = try place(args, "x", "y")
        let width = max(44, CGFloat(number(args, "width") ?? 0) / Screen.normalizedMax * bounds.width)
        let height = max(32, CGFloat(number(args, "height") ?? 0) / Screen.normalizedMax * bounds.height)
        overlay.highlight(CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height),
                          label: args["label"] as? String)
    }

    // MARK: Arguments

    private func number(_ args: [String: Any], _ name: String) -> Double? {
        let value = args[name] as? Double ?? (args[name] as? String).flatMap(Double.init)
        return value?.isFinite == true ? value : nil
    }

    private func text(_ args: [String: Any], _ name: String) throws -> String {
        guard let value = args[name] as? String, !value.isEmpty else { throw ActionError("Missing \(name)") }
        return value
    }

    private func optionalPoint(_ args: [String: Any]) -> CGPoint? { try? point(args) }

    /// Where the mouse goes.
    private func point(_ args: [String: Any], _ xName: String = "x", _ yName: String = "y") throws -> CGPoint {
        Screen.avoidingHotCorner(try place(args, xName, yName), in: bounds)
    }

    private func place(_ args: [String: Any], _ xName: String, _ yName: String) throws -> CGPoint {
        guard let x = number(args, xName), let y = number(args, yName) else { throw ActionError("Missing \(xName) or \(yName)") }
        return Screen.toScreen(x: x, y: y, in: bounds)
    }
}

extension Int {
    /// Model-supplied numbers can be anything; a plain Int(_:) traps when out of range.
    init(clamped value: Double) { self = Int(Swift.min(Swift.max(value, -1_000_000), 1_000_000)) }
}
