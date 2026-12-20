import AppKit
import AVFoundation
import SwiftUI

enum Permissions {
    static var microphone: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
    static var accessibility: Bool { AXIsProcessTrusted() }
    static var screen: Bool { CGPreflightScreenCaptureAccess() }
    static var missingCount: Int { [microphone, accessibility, screen].filter { !$0 }.count }
    static var allGranted: Bool { missingCount == 0 }

    static func requestMicrophone() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        } else {
            openSettings("Privacy_Microphone")
        }
    }

    static func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) { openSettings("Privacy_Accessibility") }
    }

    static func requestScreen() {
        if !CGRequestScreenCaptureAccess() { openSettings("Privacy_ScreenCapture") }
    }

    static func openSettings(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }
}

/// The setup window. Chromeless, so the view draws everything but the close button.
@MainActor
final class SetupWindow {
    private var window: NSWindow?

    func show<V: View>(_ view: V) {
        close()
        let host = NSHostingController(rootView: view)
        host.safeAreaRegions = []
        host.sizingOptions = .preferredContentSize // grows when an error or button appears
        let window = NSWindow(contentViewController: host)
        window.title = "Spacedive"
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.level = .floating
        // The view hasn't been laid out yet, and center() would use an empty size.
        window.setContentSize(host.view.fittingSize)
        window.center()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.close()
        window = nil
    }
}

/// Icon, title and one line of text over a soft glow; shared by both setup steps.
private struct SetupPage<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 92, height: 92)
            Text(title).font(.system(size: 23, weight: .bold)).padding(.top, 12)
            Text(subtitle).font(.system(size: 13)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).padding(.top, 5)
            content.padding(.top, 24)
        }
        .padding(.horizontal, 34)
        .padding(.top, 44)
        .padding(.bottom, 26)
        .frame(width: 420)
        .background {
            ZStack(alignment: .top) {
                Color(nsColor: .windowBackgroundColor)
                Ellipse().fill(Brand.gradient).frame(width: 380, height: 190).blur(radius: 80).opacity(0.38).offset(y: -70)
            }
            .clipped()
        }
    }
}

private struct PrimaryButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 40)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(LinearGradient(colors: [Brand.blue, Brand.violet], startPoint: .leading, endPoint: .trailing)))
            .brightness(configuration.isPressed ? -0.08 : 0)
            .opacity(enabled ? 1 : 0.4)
    }
}

struct APIKeyView: View {
    var initialError: String?
    @State var speech: Transcriber
    @State private var language = Settings.speechLanguage
    let onSaved: () -> Void
    @State private var port = String(Settings.llamaPort)
    @State private var vision = Settings.vision
    @State private var status = ""
    @State private var saving: Task<Void, Never>?
    private var needsKey: Bool { provider != .llama || speech == .cloud }
    private var disclosure: String {
        if provider == .gemini { return "Gemini Live receives audio, commands and screen images." }
        let audio = speech == .cloud ? "Audio goes to OpenAI." : "Whisper Tiny runs on this Mac after the first download."
        let destination = provider == .llama ? "local llama-server" : "OpenAI"
        return audio + " Commands and " + (provider == .llama && !vision ? "tool results" : "screenshots") + " go to " + destination + "."
    }
    @State private var provider = Settings.planner
    @State private var modelID = Settings.planner.modelID
    @State private var key = ""
    private var candidateKey: String { trimmed.isEmpty ? Settings.key(for: provider) ?? "" : trimmed }
    @State private var error: String?
    @State private var checking = false
    @FocusState private var focused: Bool

    private var trimmed: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        SetupPage(title: "Meet Spacedive", subtitle: disclosure) {
            VStack(spacing: 12) {
                Picker("Model", selection: $provider) {
                    ForEach(Planner.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .disabled(checking)
                .onChange(of: provider) { old, new in
                    if old.account != new.account { key = "" }
                    if new == .llama { speech = .whisper }
                    modelID = new == .llama && new.modelID == new.defaultID ? "" : new.modelID
                    error = nil
                }
                if provider != .gemini {
                    if provider == .llama {
                        HStack {
                            Text("127.0.0.1")
                            TextField("Port", text: $port).frame(width: 65)
                            TextField("Model ID (auto)", text: $modelID)
                        }
                        Toggle("Send screenshots to vision model", isOn: $vision)
                    } else {
                        TextField("OpenAI model ID", text: $modelID)
                    }
                    Picker("Speech recognition", selection: $speech) {
                        ForEach(Transcriber.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Speech language", selection: $language) {
                        ForEach(SpeechLanguage.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }
                if needsKey {
                    if provider == .llama { Text("OpenAI key for transcription only").font(.caption) }
                    HStack(spacing: 9) {
                        Image(systemName: "key.fill").foregroundStyle(.secondary)
                        SecureField(Settings.key(for: provider) == nil ? "Paste API key" : "Use saved key or paste another", text: $key)
                            .textFieldStyle(.plain)
                            .focused($focused)
                            .onSubmit(save)
                        if key.isEmpty {
                            Button("Paste") { key = NSPasteboard.general.string(forType: .string) ?? "" }
                                .buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(Brand.blue)
                        }
                    }
                    .font(.system(size: 13))
                    .padding(.horizontal, 13)
                    .frame(height: 42)
                    .background {
                        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                        shape.fill(.background).overlay(shape.strokeBorder(focused ? AnyShapeStyle(Brand.blue) : AnyShapeStyle(.primary.opacity(0.13)), lineWidth: focused ? 1.5 : 1))
                    }
                }
                if checking { Text(status).font(.caption) }
                if let message = error ?? initialError {
                    Label(message, systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: 12)).foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                }
                Button(action: save) {
                    if checking { ProgressView().controlSize(.small).tint(.white) } else { Text("Continue") }
                }
                .buttonStyle(PrimaryButton())
                .keyboardShortcut(.defaultAction)
                .disabled((needsKey && candidateKey.isEmpty) || checking)
                if needsKey {
                    HStack(spacing: 5) {
                        Image(systemName: "lock.fill").font(.system(size: 9))
                        Text("Kept in your Keychain.")
                        Link("Get a key", destination: URL(string: provider == .gemini ? "https://aistudio.google.com/apikey" : "https://platform.openai.com/api-keys")!).foregroundStyle(Brand.blue)
                    }
                    .font(.system(size: 12)).foregroundStyle(.secondary).padding(.top, 4)
                }
            }
            .disabled(checking)
        }
        .onAppear { focused = needsKey }
        .onDisappear { saving?.cancel() }
    }

    private func save() {
        guard !checking else { return }
        let candidate = needsKey ? candidateKey : ""
        guard !needsKey || !candidate.isEmpty else { return }
        checking = true
        status = "Checking model…"
        error = nil
        saving = Task {
            defer { checking = false }
            do {
                var id = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
                let number = UInt16(port) ?? 0
                // Changing only the recognizer should not require a live planning server.
                let unchanged = provider == Settings.planner && id == provider.modelID &&
                    (provider != .llama || number == Settings.llamaPort) && key.isEmpty && Settings.configured
                if unchanged && provider != .gemini && (speech != Settings.transcriber || language != Settings.speechLanguage) {
                    status = "Changing speech recognition…"
                } else if provider == .llama {
                    guard number > 0 else { throw ActionError("Use a port between 1 and 65535.") }
                    id = try await LlamaServer(port: number, model: id, vision: vision).discover()
                } else if provider == .gemini {
                    if let problem = await LiveClient.checkKey(candidate) { throw ActionError(problem) }
                } else {
                    guard !id.isEmpty else { throw ActionError("Enter an OpenAI model ID.") }
                    if let problem = await OpenAIPlanner.check(candidate, id: id) { throw ActionError(problem) }
                }
                if provider != .gemini && speech == .whisper {
                    status = "Preparing Whisper Tiny · First use downloads the model…"
                    try await WhisperTiny.shared.prepare()
                }
                guard !Task.isCancelled else { return }
                if needsKey && !trimmed.isEmpty && !Settings.saveAPIKey(candidate, provider: provider) {
                    throw ActionError("Couldn't save the key to the Keychain.")
                }
                if provider == .llama {
                    Settings.llamaPort = number
                    Settings.vision = vision
                }
                if provider != .gemini {
                    Settings.transcriber = speech
                    Settings.speechLanguage = language
                }
                Settings.select(provider, id: id)
                onSaved()
            } catch {
                self.error = status + " " + error.localizedDescription
            }
        }
    }
}

struct PermissionsView: View {
    let onGranted: () -> Void
    @State private var microphone = Permissions.microphone
    @State private var accessibility = Permissions.accessibility
    @State private var screen = Permissions.screen
    @State private var askedForScreen = false
    @State private var done = false
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        SetupPage(title: "Three quick permissions", subtitle: "Spacedive needs to hear you, see the screen\nand use the mouse and keyboard.") {
            VStack(spacing: 10) {
                row("mic.fill", "Microphone", "Hears what you ask for", .green, microphone, Permissions.requestMicrophone)
                row("cursorarrow.click.2", "Accessibility", "Clicks, types and scrolls", Brand.blue, accessibility, Permissions.requestAccessibility)
                row("rectangle.inset.filled.on.rectangle", "Screen Recording", "Sees what you're talking about", Brand.violet, screen) {
                    askedForScreen = true
                    Permissions.requestScreen()
                }
                if askedForScreen && !screen {
                    // macOS applies this one only to a newly started app.
                    Button("Turned it on? Relaunch to finish", action: AppDelegate.relaunch).buttonStyle(PrimaryButton()).padding(.top, 6)
                }
            }
        }
        .animation(.spring(duration: 0.35), value: [microphone, accessibility, screen, askedForScreen])
        .onReceive(timer) { _ in
            microphone = Permissions.microphone
            accessibility = Permissions.accessibility
            screen = Permissions.screen
            if microphone && accessibility && screen && !done {
                done = true
                onGranted()
            }
        }
    }

    private func row(_ icon: String, _ title: String, _ reason: String, _ tint: Color, _ granted: Bool, _ request: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(tint.gradient))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(reason).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 20)).foregroundStyle(.green)
                    .transition(.scale.combined(with: .opacity))
            } else {
                Button("Allow", action: request)
                    .buttonStyle(.plain).font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 13).padding(.vertical, 6)
                    .background(Capsule().fill(.primary.opacity(0.09)))
            }
        }
        .padding(11)
        .background {
            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
            shape.fill(.primary.opacity(0.045)).overlay(shape.strokeBorder(.primary.opacity(0.08)))
        }
    }
}
