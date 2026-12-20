import Foundation

struct ToolCall {
    let id: String
    let name: String
    let args: [String: Any]
}

struct ToolResponse {
    let id: String
    let name: String
    var body: [String: Any]
    /// The screen after the action. It has to travel inside the response: frames sent
    /// on the video stream while a tool call is open never reach the model.
    var screenshot: Data?

    var json: [String: Any] {
        var json: [String: Any] = ["id": id, "name": name, "response": body]
        if let screenshot {
            json["parts"] = [["inlineData": ["mimeType": "image/jpeg", "data": screenshot.base64EncodedString()]]]
        }
        return json
    }
}

struct LiveFailure: Error {
    enum Kind { case invalidKey, billing, modalityRefused, rateLimited, unavailable, timeout, network, unknown }
    let kind: Kind
    /// The server's own words, or "" when it closed without a reason.
    let detail: String

    /// Retrying can't fix these; the user has to do something first.
    var needsUser: Bool { kind == .invalidKey || kind == .billing }

    var message: String {
        switch kind {
        case .invalidKey: return "Gemini rejected the API key."
        case .billing:
            if detail.lowercased().contains("credits") { return "Your Gemini credits are used up. Top up in AI Studio." }
            return detail.isEmpty ? "Gemini Live needs a key with billing enabled." : detail
        case .modalityRefused: return detail
        case .rateLimited: return "Gemini rate limit hit. Retrying…"
        case .unavailable: return "Gemini is unavailable right now. Retrying…"
        case .timeout: return "Gemini took too long to connect. Retrying…"
        case .network: return "Can't reach Gemini. Retrying…"
        case .unknown: return detail.isEmpty ? "Gemini closed the session. Retrying…" : detail
        }
    }

    static func classify(_ raw: String) -> Kind {
        let text = raw.lowercased()
        func has(_ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
        if has("api[ _]key not valid|invalid api key|api_key_invalid|api key expired|api key not found|unauthenticated|invalid authentication|unregistered callers") { return .invalidKey }
        if has("response modalit") { return .modalityRefused }
        if has("rate limit|too many requests|per minute|requests per") { return .rateLimited }
        if has("quota|resource[ _]exhausted|billing|credits|prepayment|free[ _-]?tier|paid[ _-]?tier|429") { return .billing }
        if has("unavailable|internal error|try again later|deadline|503|500") { return .unavailable }
        return .unknown
    }
}

enum LiveEvent {
    case ready
    case audio(Data)
    case outputText(String)
    case inputText(String)
    case interrupted
    case turnComplete
    case toolCalls([ToolCall])
    case toolCallsCancelled([String])
    case resumeHandle(String)
    case goAway
    case closed(LiveFailure)
}

/// One thing the user said and the reply to it.
struct Exchange {
    let heard: String
    let said: String
}

/// What Gemini answers with. The API takes exactly one per connection.
enum OutputModality: String { case audio = "AUDIO", text = "TEXT" }

/// One WebSocket connection to the Gemini Live API. Make a new one to reconnect.
/// Everything, callbacks included, runs on the main queue.
final class LiveClient: NSObject {
    static let model = "gemini-4-live"
    private static let endpoint = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    private static let setupTimeout: TimeInterval = 15

    var onEvent: ((LiveEvent) -> Void)?
    private(set) var isReady = false

    private(set) var planner: OpenAIPlanner?
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var finished = false

    func connect(apiKey: String, output: OutputModality, voice: Voice, tools: [[String: Any]], resumeHandle: String?) {
        if Settings.planner != .gemini {
            planner = OpenAIPlanner(key: apiKey, provider: Settings.planner) { [weak self] in self?.onEvent?($0) }
            isReady = true
            onEvent?(.ready)
            return
        }
        var url = URLComponents(string: Self.endpoint)!
        url.queryItems = [URLQueryItem(name: "key", value: apiKey)]

        let session = URLSession(configuration: .ephemeral, delegate: nil, delegateQueue: .main)
        let task = session.webSocketTask(with: url.url!)
        task.maximumMessageSize = 32 * 1024 * 1024
        self.session = session
        self.task = task
        task.resume()
        receive()
        send(Self.setupMessage(output: output, voice: voice, tools: tools, resumeHandle: resumeHandle))

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.setupTimeout) { [weak self] in
            guard let self, !self.isReady else { return }
            self.finish(LiveFailure(kind: .timeout, detail: ""))
        }
    }

    static func setupMessage(output: OutputModality, voice: Voice, tools: [[String: Any]], resumeHandle: String?) -> [String: Any] {
        var generation: [String: Any] = [
            "responseModalities": [output.rawValue],
            // At the default quality clicks on small buttons land a button or two off.
            "mediaResolution": "MEDIA_RESOLUTION_HIGH",
        ]
        if output == .audio { generation["speechConfig"] = ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": voice.rawValue]]] }
        var setup: [String: Any] = [
            "model": "models/\(model)",
            "generationConfig": generation,
            "systemInstruction": ["parts": [["text": Prompt.instruction]]],
            "tools": tools,
            "realtimeInputConfig": [
                "automaticActivityDetection": [
                    "disabled": false,
                    // The mic is always open, and every false start interrupts a running
                    // task, so typing and background noise must not count as speech.
                    "startOfSpeechSensitivity": "START_SENSITIVITY_LOW",
                    "endOfSpeechSensitivity": "END_SENSITIVITY_HIGH",
                    "silenceDurationMs": 500,
                ],
            ],
            "inputAudioTranscription": [String: Any](),
            // Connections last ~10 minutes; the handle carries the conversation over.
            "sessionResumption": resumeHandle.map { ["handle": $0] } ?? [String: String](),
            // Lifts the 2-minute audio+video cap and keeps screenshots from piling
            // up in a context that is billed again on every turn.
            "contextWindowCompression": [
                "triggerTokens": "25000",
                "slidingWindow": ["targetTokens": "12000"],
            ],
        ]
        if output == .audio { setup["outputAudioTranscription"] = [String: Any]() }
        return ["setup": setup]
    }

    // MARK: Sending

    func sendAudio(_ pcm16k: Data) {
        if let planner { if planner.pcm.count < 32000 * 120 { planner.pcm.append(pcm16k) }; return }
        sendRealtime(["audio": ["mimeType": "audio/pcm;rate=16000", "data": pcm16k.base64EncodedString()]])
    }

    /// Gives a fresh connection the conversation so far, without asking for a reply.
    func sendHistory(_ exchanges: [Exchange]) {
        guard isReady, !exchanges.isEmpty else { return }
        send(Self.historyMessage(exchanges))
    }

    static func historyMessage(_ exchanges: [Exchange]) -> [String: Any] {
        let turns = exchanges.flatMap { [(role: "user", text: $0.heard), (role: "model", text: $0.said)] }
            .filter { !$0.text.isEmpty }
            .map { ["role": $0.role, "parts": [["text": $0.text]]] as [String: Any] }
        return ["clientContent": ["turns": turns, "turnComplete": false] as [String: Any]]
    }

    func sendText(_ text: String) {
        if let planner { planner.start(text); return }
        sendRealtime(["text": text])
    }

    /// Tells the server the mic went quiet, so it finishes the turn and stops waiting for audio.
    func endAudioStream() {
        if let planner { planner.voice(); return }
        sendRealtime(["audioStreamEnd": true])
    }

    func sendFrame(_ jpeg: Data) {
        if let planner { planner.frame = jpeg; return }
        sendRealtime(["video": ["mimeType": "image/jpeg", "data": jpeg.base64EncodedString()]])
    }

    func sendToolResponses(_ responses: [ToolResponse]) {
        if let planner { planner.resume(responses); return }
        guard isReady else { return }
        send(["toolResponse": ["functionResponses": responses.map(\.json)]])
    }

    private func sendRealtime(_ input: [String: Any]) {
        guard isReady else { return }
        send(["realtimeInput": input])
    }

    private func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message),
              let text = String(data: data, encoding: .utf8) else { return }
        // A failed send always surfaces through receive() too, with the close reason.
        task?.send(.string(text)) { _ in }
    }

    /// Closes quietly: no .closed event.
    func close() {
        planner?.cancel()
        planner = nil
        onEvent = nil
        finished = true
        isReady = false
        task?.cancel(with: .normalClosure, reason: nil)
        session?.finishTasksAndInvalidate()
        task = nil
        session = nil
    }

    private func finish(_ failure: LiveFailure) {
        guard !finished else { return }
        let handler = onEvent
        close()
        handler?(.closed(failure))
    }

    // MARK: Receiving

    private func receive() {
        task?.receive { [weak self] result in
            guard let self, !self.finished else { return }
            switch result {
            case .success(let message):
                switch message {
                case .data(let data): self.handle(data)
                case .string(let text): self.handle(Data(text.utf8))
                @unknown default: break
                }
                self.receive()
            case .failure:
                self.finish(self.closeFailure())
            }
        }
    }

    private func closeFailure() -> LiveFailure {
        let reason = task?.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        if let code = task?.closeCode, code != .invalid {
            return LiveFailure(kind: LiveFailure.classify(reason), detail: reason)
        }
        return LiveFailure(kind: .network, detail: "")
    }

    private func handle(_ data: Data) {
        guard let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        for event in Self.parse(message) {
            if case .ready = event { isReady = true }
            onEvent?(event)
        }
    }

    /// One server message can carry several things at once, so this returns a list.
    static func parse(_ message: [String: Any]) -> [LiveEvent] {
        var events: [LiveEvent] = []
        if message["setupComplete"] != nil { events.append(.ready) }

        if let content = message["serverContent"] as? [String: Any] {
            if content["interrupted"] as? Bool == true { events.append(.interrupted) }
            if let text = (content["inputTranscription"] as? [String: Any])?["text"] as? String {
                events.append(.inputText(text))
            }
            let parts = (content["modelTurn"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
            for part in parts {
                if let base64 = (part["inlineData"] as? [String: Any])?["data"] as? String,
                   let pcm = Data(base64Encoded: base64) {
                    events.append(.audio(pcm))
                }
                if let text = part["text"] as? String, part["thought"] as? Bool != true {
                    events.append(.outputText(text))
                }
            }
            if let text = (content["outputTranscription"] as? [String: Any])?["text"] as? String {
                events.append(.outputText(text))
            }
            if content["turnComplete"] as? Bool == true { events.append(.turnComplete) }
        }

        if let calls = (message["toolCall"] as? [String: Any])?["functionCalls"] as? [[String: Any]] {
            events.append(.toolCalls(calls.compactMap { call in
                guard let id = call["id"] as? String, let name = call["name"] as? String else { return nil }
                return ToolCall(id: id, name: name, args: call["args"] as? [String: Any] ?? [:])
            }))
        }
        if let ids = (message["toolCallCancellation"] as? [String: Any])?["ids"] as? [String] {
            events.append(.toolCallsCancelled(ids))
        }
        if let update = message["sessionResumptionUpdate"] as? [String: Any],
           update["resumable"] as? Bool == true,
           let handle = update["newHandle"] as? String, !handle.isEmpty {
            events.append(.resumeHandle(handle))
        }
        if message["goAway"] != nil { events.append(.goAway) }
        return events
    }

    // MARK: Key check

    /// Returns a problem to show the user, or nil when the key looks usable.
    static func checkKey(_ key: String) async -> String? {
        var request = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model)")!)
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        request.timeoutInterval = 10
        do {
            let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 { return nil }
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let reason = (body?["error"] as? [String: Any])?["message"] as? String
            return reason ?? "Gemini answered with HTTP \(status)."
        } catch {
            return "Couldn't reach Gemini: \(error.localizedDescription)"
        }
    }
}
