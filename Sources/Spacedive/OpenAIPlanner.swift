import Foundation
import OpenAI

/// Main-queue adapter between the turn-based Responses API and the live agent.
final class OpenAIPlanner {
    enum Stage: Equatable { case idle, transcribing, thinking }
    var onStage: ((Stage) -> Void)?
    private(set) var stage = Stage.idle {
        didSet { if stage != oldValue { onStage?(stage) } }
    }
    typealias Recognizer = (Data, SpeechLanguage) async throws -> String
    private let recognize: Recognizer
    private let api: OpenAI
    private let provider: Planner
    let speech: Transcriber
    private let local: LlamaServer?
    private var conversation: [LlamaServer.Message] = []
    private let emit: (LiveEvent) -> Void
    private var request: Task<Void, Never>?
    private var messages: [InputItem] = []
    private var history: [Exchange] = []
    private var waiting: String?
    private var prompt = ""
    var frame: Data?
    var pcm = Data()

    init(key: String, provider: Planner, server: LlamaServer? = nil, recognizer: Recognizer? = nil, emit: @escaping (LiveEvent) -> Void) {
        let api = OpenAI(apiToken: key)
        self.api = api
        self.provider = provider
        let speech = Settings.transcriber
        self.speech = speech
        recognize = recognizer ?? { audio, language in
            if speech == .whisper {
                return try await WhisperTiny.shared.transcribe(audio, language: language)
            }
            let result = try await api.audioTranscriptions(query: Self.transcriptionQuery(audio, language: language))
            return result.text
        }
        local = provider == .llama ? server ?? LlamaServer(port: Settings.llamaPort, model: provider.modelID, vision: Settings.vision) : nil
        self.emit = emit
    }

    static func check(_ key: String, id: String) async -> String? {
        do {
            _ = try await OpenAI(apiToken: key).model(query: .init(model: id))
            return nil
        } catch { return "Cannot access \(id). Check your model ID, OpenAI key and network." }
    }

    func cancel() {
        request?.cancel()
        request = nil
        stage = .idle
        waiting = nil
        messages = []
        conversation = []
        pcm = Data()
    }

    func voice() {
        guard stage == .idle, waiting == nil, pcm.count > 3200 else { pcm = Data(); return }
        let audio = pcm
        start(nil, audio: audio)
    }

    func start(_ text: String?, audio: Data? = nil, explicit: Bool = false) {
        cancel()
        // Keep a single language for this utterance even if the menu changes mid-request.
        let language = Settings.speechLanguage
        stage = audio == nil ? .thinking : .transcribing
        perform {
            if let audio {
                let transcript = try await self.recognize(audio, language)
                try Task.checkCancellation()
                self.prompt = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !self.prompt.isEmpty else {
                    if explicit { throw ActionError("Речь не распознана. Попробуй повторить фразу.") }
                    self.stage = .idle
                    self.emit(.turnComplete)
                    return
                }
                self.stage = .thinking
                self.emit(.inputText(self.prompt))
            } else { self.prompt = text ?? "" }
            if let local = self.local {
                let mode = local.vision ? "" : "\nYou cannot see screenshots. Use look_again for accessibility elements. Never guess coordinates."
                self.conversation = [["role": "system", "content": Prompt.instruction + mode]]
                for exchange in self.history.suffix(6) {
                    self.conversation.append(["role": "user", "content": exchange.heard])
                    self.conversation.append(["role": "assistant", "content": exchange.said])
                }
                self.conversation.append(["role": "user", "content": self.prompt])
                return try await self.localStep(local)
            }
            for exchange in self.history.suffix(6) {
                self.messages.append(.inputMessage(.init(role: .user, content: .textInput(exchange.heard))))
                self.messages.append(.inputMessage(.init(role: .assistant, content: .textInput(exchange.said))))
            }
            self.messages.append(.inputMessage(.init(role: .user, content: .textInput(self.prompt))))
            try await self.step()
        }
    }

    func resume(_ responses: [ToolResponse]) {
        guard let response = responses.first, response.id == waiting else { return }
        waiting = nil
        perform {
            let data = try JSONSerialization.data(withJSONObject: response.body)
            if let local = self.local {
                self.conversation.append(["role": "tool", "tool_call_id": response.id, "name": response.name,
                                          "content": String(decoding: data, as: UTF8.self)])
                if let image = response.screenshot { self.frame = image }
                return try await self.localStep(local)
            }
            self.messages.append(.item(.functionCallOutputItemParam(.init(
                callId: response.id, _type: .functionCallOutput, output: .case1(String(decoding: data, as: UTF8.self))))))
            if let image = response.screenshot { self.frame = image }
            try await self.step()
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        request = Task { @MainActor in
            do {
                try Task.checkCancellation()
                try await action()
            } catch {
                guard !Task.isCancelled else { return }
                let source = self.stage == .transcribing ? self.speech.rawValue : self.provider.rawValue
                self.stage = .idle
                self.emit(.outputText(source + " · " + error.localizedDescription))
                self.emit(.turnComplete)
            }
        }
    }

    @MainActor static func tools() throws -> [Tool] {
        try Toolbox.functions.map { declaration in
            guard let name = declaration["name"] as? String else { throw ActionError("Missing tool name") }
            var schema = declaration["parameters"] as? [String: Any] ?? [:]
            schema["type"] = "object"
            var fields = schema["properties"] as? [String: [String: Any]] ?? [:]
            for (key, field) in fields { fields[key]?["type"] = (field["type"] as? String)?.lowercased() }
            schema["properties"] = fields
            let data = try JSONSerialization.data(withJSONObject: schema)
            return .functionTool(.init(name: name, description: declaration["description"] as? String,
                parameters: try JSONDecoder().decode(JSONSchema.self, from: data), strict: false))
        }
    }

    @MainActor static func chatTools() throws -> [LlamaServer.Message] {
        let data = try JSONEncoder().encode(tools())
        guard let functions = try JSONSerialization.jsonObject(with: data) as? [LlamaServer.Message] else {
            throw ActionError("Cannot encode llama.cpp tools")
        }
        return functions.map { item in
            var function = item
            function.removeValue(forKey: "type")
            function.removeValue(forKey: "strict")
            return ["type": "function", "function": function]
        }
    }

    @MainActor private func localStep(_ server: LlamaServer) async throws {
        let reply = try await server.complete(messages: conversation, frame: frame, tools: Self.chatTools())
        try Task.checkCancellation()
        switch reply {
        case .action(let call, let message):
            conversation.append(message)
            waiting = call.id
            emit(.toolCalls([call]))
        case .text(let text):
            conversation = []
            finish(text)
        }
    }

    @MainActor func query() throws -> CreateModelResponseQuery {
        var input = messages
        if let frame {
            let url = "data:image/jpeg;base64," + frame.base64EncodedString()
            input.append(.inputMessage(.init(role: .user, content: .inputItemContentList([
                .inputImage(.init(_type: .inputImage, imageUrl: url, detail: .high))
            ]))))
        }
        return CreateModelResponseQuery(input: .inputItemList(input), model: provider.modelID,
            instructions: Prompt.instruction, parallelToolCalls: false,
            reasoning: provider == .luna ? nil : .init(effort: .medium), store: false, tools: try Self.tools())
    }

    @MainActor private func step() async throws {
        let result = try await api.responses.createResponse(query: query())
        try Task.checkCancellation()
        for item in result.output {
            guard case .functionToolCall(let call) = item else { continue }
            guard let args = try JSONSerialization.jsonObject(with: Data(call.arguments.utf8)) as? [String: Any],
                  Toolbox.functions.contains(where: { $0["name"] as? String == call.name })
            else { throw ActionError("Invalid OpenAI tool call") }
            messages.append(.item(.functionToolCall(call)))
            waiting = call.callId
            emit(.toolCalls([ToolCall(id: call.callId, name: call.name, args: args)]))
            return
        }
        // The REST response can omit the SDK convenience field output_text.
        var parts = [String]()
        for case .outputMessage(let message) in result.output {
            for content in message.content {
                switch content {
                case .outputTextContent(let value): parts.append(value.text)
                case .refusalContent(let value): parts.append(value.refusal)
                }
            }
        }
        let reply = parts.isEmpty ? result.outputText ?? "" : parts.joined()
        finish(reply)
    }

    private func finish(_ reply: String) {
        stage = .idle
        if !reply.isEmpty {
            history = Array((history + [Exchange(heard: prompt, said: reply)]).suffix(6))
            emit(.outputText(reply))
        }
        messages = []
        emit(.turnComplete)
    }

    static func transcriptionQuery(_ pcm: Data, language: SpeechLanguage) -> AudioTranscriptionQuery {
        AudioTranscriptionQuery(file: wav(pcm), fileType: .wav, model: "gpt-4o-mini-transcribe",
                                language: language.code)
    }

    static func wav(_ audio: Data) -> Data {
        var data = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        append(UInt32(audio.count + 36))
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(16000))
        append(UInt32(32000))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(UInt32(audio.count))
        data.append(audio)
        return data
    }
}
