import AVFoundation

/// Delivers 16 kHz PCM16 mono on the main queue.
final class AudioIO {
    /// A PCM16 chunk, and what the local detector made of it.
    var onChunk: ((Data, SpeechDetector) -> Void)?

    /// Loudness of the last mic chunk, 0 to 1.
    var level: Float { Self.meter(speech.level) }

    static func meter(_ rms: Float) -> Float {
        min(1, max(0, (20 * log10(max(rms, 0.00001)) + 72) / 58))
    }

    private static let queue = DispatchQueue(label: "com.spacedive.audio", qos: .userInitiated)

    private struct Running {
        let engine: AVAudioEngine
        /// Tells its chunks from those of an engine it replaced.
        let id: Int

        func stop() {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
    }

    private var running: Running?
    /// Counts starts and stops, so a start that was overtaken is thrown away.
    private var latest = 0
    private var isStarting = false
    private var configObserver: NSObjectProtocol?
    private var speech = SpeechDetector()

    /// Returns at once. What ran before keeps listening until the new engine takes over, so
    /// nothing that is said in between gets lost.
    func start(capture: HeldCapture? = nil, failed: @escaping (Error) -> Void) {
        latest += 1
        let id = latest
        isStarting = true
        let deliver = { [weak self] (pcm: Data) in
            // Commit PCM before dispatching meter updates. A key-up can overtake
            // queued UI work, especially during screen capture.
            capture?.append(pcm)
            DispatchQueue.main.async { self?.deliver(pcm, from: id) }
        }
        Self.queue.async {
            let result = Result { try Self.launch(id: id, deliver: deliver) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.latest == id else { return (try? result.get())?.stop() ?? () }
                self.isStarting = false
                switch result {
                case .success(let new): self.take(over: new, capture: capture, failed: failed)
                case .failure(let error):
                    self.stop()
                    failed(error)
                }
            }
        }
    }

    private func take(over new: Running, capture: HeldCapture?, failed: @escaping (Error) -> Void) {
        tearDown()
        speech = SpeechDetector()
        running = new
        // Headphones plugged in, default device changed: the engine stops itself.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: new.engine, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard let self, let running = self.running, running.id == new.id, !self.isStarting, !running.engine.isRunning else { return }
                self.start(capture: capture, failed: failed)
            }
        }
    }

    func stop() {
        latest += 1
        isStarting = false
        tearDown()
    }

    private func tearDown() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        if let running { Self.queue.async { running.stop() } }
        running = nil
    }

    // MARK: Starting, off the main thread

    private static func launch(id: Int, deliver: @escaping (Data) -> Void) throws -> Running {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        guard input.outputFormat(forBus: 0).sampleRate > 0 else {
            throw NSError(domain: "Spacedive", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone found"])
        }
        // No explicit format: right after a device change the reported one can be
        // stale, and AVAudioEngine crashes the app on a mismatch.
        let converter = MicConverter()
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            if let pcm = converter.convert(buffer) { deliver(pcm) }
        }

        let running = Running(engine: engine, id: id)
        do {
            engine.prepare()
            try engine.start()
        } catch {
            running.stop()
            throw error
        }
        return running
    }

    // MARK: Mic

    private func deliver(_ pcm: Data, from id: Int) {
        guard let running, running.id == id else { return }
        speech.hear(pcm)
        onChunk?(pcm, speech)
    }
}

/// Turns whatever the mic delivers into 16 kHz PCM16 mono. Used on the tap's thread only.
final class MicConverter: @unchecked Sendable {
    private static let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?

    func convert(_ buffer: AVAudioPCMBuffer) -> Data? {
        let rate = buffer.format.sampleRate
        if converter?.inputFormat.sampleRate != rate {
            converter = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)
                .flatMap { AVAudioConverter(from: $0, to: Self.output) }
        }
        guard let converter, let source = buffer.floatChannelData, buffer.frameLength > 0,
              let mono = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: buffer.frameLength) else { return nil }
        // USB interfaces often put the active microphone on input 2. Mixing
        // channels can cancel opposite phases, so use the strongest one.
        mono.frameLength = buffer.frameLength
        let stride = buffer.stride
        let count = Int(buffer.frameLength)
        var selected = source[0]
        var maximum: Float = -1
        for index in 0..<Int(buffer.format.channelCount) {
            let channel = buffer.format.isInterleaved ? source[0].advanced(by: index) : source[index]
            var energy: Float = 0
            for i in 0..<count {
                let sample = channel[i * stride]
                energy += sample * sample
            }
            if energy > maximum { maximum = energy; selected = channel }
        }
        for i in 0..<count { mono.floatChannelData![0][i] = selected[i * stride] }

        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * Self.output.sampleRate / rate) + 32
        guard let result = AVAudioPCMBuffer(pcmFormat: Self.output, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: result, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return mono
        }
        guard error == nil, result.frameLength > 0 else { return nil }
        return Data(bytes: result.int16ChannelData![0], count: Int(result.frameLength) * 2)
    }
}

/// Rough local sound detector, for any chunk length. Gemini does the real turn detection;
/// this only decides what is worth sending at all.
struct SpeechDetector {
    private(set) var level: Float = 0
    private var floor: Float = 0.001
    private var loudTime: Double = 0

    /// Anything above the room's background, so quiet speech passes too.
    private(set) var isSound = false
    /// Clearly someone talking, for at least a moment.
    private(set) var isSpeech = false

    mutating func hear(_ pcm: Data) {
        let count = pcm.count / 2
        guard count > 0 else { return }
        let sum = pcm.withUnsafeBytes { raw in
            raw.bindMemory(to: Int16.self).reduce(Float(0)) { $0 + (Float($1) / 32768) * (Float($1) / 32768) }
        }
        let duration = Double(count) / 16000
        level = (sum / Float(count)).squareRoot()
        isSound = level > max(0.0015, floor * 2)
        loudTime = isSound ? loudTime + duration : 0
        isSpeech = loudTime >= 0.15
        // Follow quiet at once and noise slowly, so steady noise stops counting.
        let background = min(level, max(floor * 3, 0.002))
        floor = level < floor ? level : floor + (background - floor) * Float(min(1, duration * 0.25))
    }
}

/// Lets sound through and keeps silence on this Mac. Live audio is billed for as long as it
/// streams, and an empty room is nobody's business.
struct MicGate {
    enum Action: Equatable { case send([Data]), endStream, keepAlive, nothing }

    /// Sent ahead of the first sound, so words don't lose their beginning.
    private static let leadIn = 0.5
    /// Well past the server's own end-of-turn silence, which needs to hear the pause.
    var tail = 2.0
    /// The server hangs up after 120 seconds without a message.
    private static let keepAliveEvery = 60.0

    private var waiting: [Data] = []
    private var waitingTime = 0.0
    private var quietTime = 0.0
    private(set) var isOpen = false

    mutating func pass(_ chunk: Data, isSound: Bool) -> Action {
        let duration = Double(chunk.count / 2) / 16000
        quietTime = isSound ? 0 : quietTime + duration
        if isOpen {
            guard quietTime + 1e-6 >= tail else { return .send([chunk]) }
            isOpen = false
            quietTime = 0
            return .endStream
        }
        waiting.append(chunk)
        waitingTime += duration
        while waitingTime > Self.leadIn, waiting.count > 1 {
            waitingTime -= Double(waiting.removeFirst().count / 2) / 16000
        }
        if isSound {
            defer { waiting = []; waitingTime = 0 }
            isOpen = true
            return .send(waiting)
        }
        if quietTime >= Self.keepAliveEvery {
            quietTime = 0
            return .keepAlive
        }
        return .nothing
    }
}

/// Only samples captured between the two shortcut events belong to the turn.
struct HeldSpeech {
    private var pcm = Data()
    private static let limit = 120 * 32000
    var full: Bool { pcm.count >= Self.limit }
    var count: Int { pcm.count }

    mutating func append(_ chunk: Data) {
        pcm.append(chunk.prefix(Self.limit - pcm.count))
    }

    mutating func take() -> Data? {
        defer { self = HeldSpeech() }
        guard pcm.count > 3200 else { return nil }
        // The user explicitly delimited this utterance. Don't apply the
        // hands-free noise gate a second time to quiet syllables.
        let peak = pcm.withUnsafeBytes { bytes in
            bytes.bindMemory(to: Int16.self).reduce(0) { max($0, abs(Int($1))) }
        }
        guard peak >= 8 else { return nil }
        let gain = min(16, 8192 / peak)
        if gain > 1 {
            pcm.withUnsafeMutableBytes { raw in
                let samples = raw.bindMemory(to: Int16.self)
                for i in samples.indices { samples[i] = Int16(Int(samples[i]) * gain) }
            }
        }
        return pcm
    }
}

/// Each button press owns its own buffer, including while AVAudioEngine starts.
final class HeldCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var speech = HeldSpeech()
    private var closed = false

    func append(_ pcm: Data) {
        lock.withLock { if !closed { speech.append(pcm) } }
    }

    var full: Bool { lock.withLock { speech.full } }

    func close() -> HeldSpeech {
        lock.withLock {
            closed = true
            defer { speech = HeldSpeech() }
            return speech
        }
    }
}
