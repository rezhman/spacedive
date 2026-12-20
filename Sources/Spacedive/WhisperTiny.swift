import Foundation
@preconcurrency import WhisperKit

actor WhisperTiny {
    static let shared = WhisperTiny()
    private var loading: Task<WhisperKit, Error>?

    private func engine() async throws -> WhisperKit {
        if let loading { return try await loading.value }
        let task = Task<WhisperKit, Error> {
            let root = URL.applicationSupportDirectory.appending(path: "Spacedive/Whisper")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let marker = root.appending(path: "tiny.path")
            func load(_ folder: URL) async throws -> WhisperKit {
                let config = WhisperKitConfig(modelFolder: folder.path, tokenizerFolder: root,
                                              verbose: false, load: true, download: false)
                return try await WhisperKit(config)
            }
            if let path = try? String(contentsOf: marker, encoding: .utf8),
               FileManager.default.fileExists(atPath: path),
               let cached = try? await load(URL(fileURLWithPath: path)) { return cached }
            let folder = try await WhisperKit.download(variant: "openai_whisper-tiny", downloadBase: root)
            let model = try await load(folder)
            try folder.path.write(to: marker, atomically: true, encoding: .utf8)
            return model
        }
        loading = task
        do { return try await task.value }
        catch { loading = nil; throw error }
    }

    func prepare() async throws { _ = try await engine() }

    nonisolated static func samples(_ pcm: Data) -> [Float] {
        pcm.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count - 1, by: 2).map {
                let sample = bytes.loadUnaligned(fromByteOffset: $0, as: Int16.self)
                return Float(Int16(littleEndian: sample)) / 32768
            }
        }
    }

    nonisolated static func options(for language: SpeechLanguage) -> DecodingOptions {
        DecodingOptions(task: .transcribe, language: language.code, usePrefillPrompt: true,
                        detectLanguage: language == .automatic, skipSpecialTokens: true, withoutTimestamps: true)
    }

    func transcribe(_ pcm: Data, language: SpeechLanguage) async throws -> String {
        let model = try await engine()
        try Task.checkCancellation()
        let options = Self.options(for: language)
        let results: [TranscriptionResult] = try await model.transcribe(audioArray: Self.samples(pcm), decodeOptions: options)
        return results.map(\.text).joined(separator: " ")
    }
}
