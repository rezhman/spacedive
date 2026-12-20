import Foundation
import Security

/// A few of Gemini's prebuilt voices, under the names ChromePilot uses for them.
enum Voice: String, CaseIterable {
    case charon = "Charon", orus = "Orus", puck = "Puck", kore = "Kore", aoede = "Aoede", zephyr = "Zephyr"

    var title: String {
        switch self {
        case .charon: return "Sage"
        case .orus: return "Stone"
        case .puck: return "Joy"
        case .kore: return "Atlas"
        case .aoede: return "Melody"
        case .zephyr: return "Sunny"
        }
    }

    var character: String {
        switch self {
        case .charon: return "Smart"
        case .orus: return "Calm"
        case .puck: return "Happy"
        case .kore: return "Strong"
        case .aoede: return "Light"
        case .zephyr: return "Bright"
        }
    }
}

/// User preferences. The API key lives in the Keychain, everything else in UserDefaults.
enum SpeechLanguage: String, CaseIterable {
    case russian = "ru"
    case english = "en"
    case ukrainian = "uk"
    case automatic = "auto"

    var code: String? { self == .automatic ? nil : rawValue }

    var title: String {
        switch self {
        case .russian: return "Русский"
        case .english: return "English"
        case .ukrainian: return "Українська"
        case .automatic: return "Авто"
        }
    }
}

enum Transcriber: String, CaseIterable {
    case whisper = "Whisper Tiny"
    case cloud = "gpt-4o-mini-transcribe"
}

enum Planner: String, CaseIterable {
    case llama = "llama.cpp"
    case gemini = "Gemini Live"
    case astra = "GPT-6.3 Astra · medium"
    case sol = "GPT-6.2 Sol · medium"
    case luna = "GPT-6 Luna"

    var defaultID: String {
        switch self {
        case .llama: return "llama.cpp"
        case .gemini: return LiveClient.model
        case .astra: return "gpt-6.3-astra"
        case .sol: return "gpt-6.2-sol"
        case .luna: return "gpt-6-luna"
        }
    }
    var modelID: String { UserDefaults.standard.string(forKey: defaultID) ?? defaultID }
    var account: String { self == .gemini ? "gemini-api-key" : "openai-api-key" }
}

enum Settings {
    static var planner: Planner {
        defaults.string(forKey: "planner").flatMap(Planner.init) ?? .gemini
    }

    private static let defaults = UserDefaults.standard

    static var holdToTalk: Bool {
        get { defaults.object(forKey: "holdToTalk") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "holdToTalk") }
    }

    static var speechLanguage: SpeechLanguage {
        get { defaults.string(forKey: "speechLanguage").flatMap(SpeechLanguage.init) ?? .russian }
        set { defaults.set(newValue.rawValue, forKey: "speechLanguage") }
    }

    static var transcriber: Transcriber {
        get { defaults.string(forKey: "transcriber").flatMap(Transcriber.init) ?? (planner == .llama ? .whisper : .cloud) }
        set { defaults.set(newValue.rawValue, forKey: "transcriber") }
    }

    static var llamaPort: UInt16 {
        get { UInt16(exactly: defaults.integer(forKey: "llamaPort")).flatMap { $0 == 0 ? nil : $0 } ?? 8080 }
        set { defaults.set(Int(newValue), forKey: "llamaPort") }
    }

    static var vision: Bool {
        get { defaults.object(forKey: "llamaVision") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "llamaVision") }
    }

    static var voice: Voice {
        get { defaults.string(forKey: "voice").flatMap(Voice.init) ?? .charon }
        set { defaults.set(newValue.rawValue, forKey: "voice") }
    }

    /// Whether saying the name connects a disconnected call. Off unless asked for, because
    /// it keeps the mic, and macOS's mic indicator, on after hanging up.
    static var wakeWord: Bool {
        get { defaults.bool(forKey: "wakeWhileDisconnected") }
        set { defaults.set(newValue, forKey: "wakeWhileDisconnected") }
    }

    // MARK: API key

    private static func keyQuery(_ provider: Planner) -> [String: Any] { [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.spacedive.app",
        kSecAttrAccount as String: provider.account,
    ] }

    /// Cached so a rebuilt (re-signed) app asks for Keychain access at most once per launch.
    private static var cachedKeys: [String: String] = [:]

    static var apiKey: String? {
        if planner == .llama && transcriber == .whisper { return nil }
        return key(for: planner)
    }

    static var configured: Bool { (planner == .llama && transcriber == .whisper) || apiKey != nil }

    static func key(for provider: Planner) -> String? {
        if let key = cachedKeys[provider.account] { return key }
        var query = keyQuery(provider)
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty
        else { return nil }
        cachedKeys[provider.account] = key
        return key
    }

    static func select(_ provider: Planner, id: String) {
        defaults.set(id, forKey: provider.defaultID)
        defaults.set(provider.rawValue, forKey: "planner")
    }

    static func saveAPIKey(_ key: String, provider: Planner) -> Bool {
        let query = keyQuery(provider)
        let values = [kSecValueData as String: Data(key.utf8)]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = Data(key.utf8)
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { return false }
        cachedKeys[provider.account] = key
        return true
    }
}
