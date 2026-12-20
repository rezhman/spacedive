import Foundation

/// Only talk to the Mac's loopback interface. Never forward a cloud key or follow redirects.
private final class LocalOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct LlamaServer {
    typealias Message = [String: Any]
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpShouldSetCookies = false
        return URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
    }()
    let port: UInt16
    let model: String
    let vision: Bool
    private let transport: URLSession

    init(port: UInt16, model: String, vision: Bool, transport: URLSession? = nil) {
        self.port = port
        self.model = model
        self.vision = vision
        self.transport = transport ?? Self.session
    }

    private func send(_ path: String, body: Message? = nil) async throws -> Message {
        let url = URL(string: "http://127.0.0.1:\(port)/v1/\(path)")!
        var request = URLRequest(url: url, timeoutInterval: body == nil ? 6 : 180)
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await transport.data(for: request)
        let object = try? JSONSerialization.jsonObject(with: data) as? Message
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, let object else {
            let error = object?["error"] as? Message
            throw ActionError(error?["message"] as? String ?? "llama-server HTTP \(status) on port \(port)")
        }
        return object
    }

    func discover() async throws -> String {
        let response = try await send("models")
        let ids = (response["data"] as? [Message] ?? []).compactMap { $0["id"] as? String }
        if !model.isEmpty, ids.contains(model) { return model }
        guard model.isEmpty, ids.count == 1, let first = ids.first else {
            throw ActionError("Enter a loaded model ID. Available: " + ids.joined(separator: ", "))
        }
        return first
    }

    func body(messages: [Message], frame: Data?, tools: [Message]) -> Message {
        var input = messages
        if vision, let frame {
            let image: Message = ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + frame.base64EncodedString()]]
            if var last = input.last, last["role"] as? String == "user", let text = last["content"] as? String {
                last["content"] = [["type": "text", "text": text], image]
                input[input.count - 1] = last
            } else {
                input.append(["role": "user", "content": [image]])
            }
        }
        return ["model": model, "messages": input, "tools": tools, "stream": false,
                "parallel_tool_calls": false, "temperature": 0.1]
    }

    enum Reply {
        case text(String)
        case action(ToolCall, Message)
    }

    static func parse(_ response: Message, names: Set<String>) throws -> Reply {
        guard let choice = (response["choices"] as? [Message])?.first,
              choice["finish_reason"] as? String != "length",
              let message = choice["message"] as? Message else { throw ActionError("Incomplete llama.cpp reply") }
        if let calls = message["tool_calls"] as? [Message], !calls.isEmpty {
            guard calls.count == 1, let function = calls[0]["function"] as? Message,
                  let name = function["name"] as? String, names.contains(name) else {
                throw ActionError("Expected one supported tool call. Check the model and --jinja.")
            }
            let id = (calls[0]["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString
            let raw = function["arguments"]
            let data: Data
            if let text = raw as? String { data = Data(text.utf8) }
            else if let fields = raw as? Message { data = try JSONSerialization.data(withJSONObject: fields) }
            else { throw ActionError("Missing tool arguments") }
            guard let args = try JSONSerialization.jsonObject(with: data) as? Message else {
                throw ActionError("Expected a JSON object for tool arguments")
            }
            let normalized: Message = ["id": id, "type": "function",
                                       "function": ["name": name, "arguments": String(decoding: data, as: UTF8.self)]]
            return .action(ToolCall(id: id, name: name, args: args),
                           ["role": "assistant", "content": "", "tool_calls": [normalized]])
        }
        guard let text = message["content"] as? String, !text.isEmpty else { throw ActionError("Empty llama.cpp reply") }
        return .text(text)
    }

    func complete(messages: [Message], frame: Data?, tools: [Message]) async throws -> Reply {
        let response = try await send("chat/completions", body: body(messages: messages, frame: frame, tools: tools))
        let names = Set(tools.compactMap { ($0["function"] as? Message)?["name"] as? String })
        return try Self.parse(response, names: names)
    }
}
