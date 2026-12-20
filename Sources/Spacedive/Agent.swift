import AppKit
import Combine
import os

/// Routes speech, screenshots, captions and tool calls for the active provider.
@MainActor
final class Agent: ObservableObject {
    enum Phase: Equatable {
        /// Not set up yet.
        case off
        /// Hung up. The wake word or the Connect button starts the next call.
        case disconnected
        case connecting, ready
        case failed(String)
    }

    @Published private(set) var phase: Phase = .off { didSet { updateMood() } }
    /// Mic off and replies as text, for typing instead of talking.
    @Published private(set) var quiet = false
    var isOnCall: Bool { phase == .ready || phase == .connecting }
    /// No call, but set up for one: hung up, or the last one failed.
    private var isWaiting: Bool { if case .failed = phase { return true } else { return phase == .disconnected } }
    /// The latest exchange.
    private var heardText = ""
    private var saidText = ""
    private var saidAt = Date.distantPast
    /// Gemini refused the key; the argument says why.
    var onKeyRejected: ((String) -> Void)?
    /// Called right before tools run.
    var onTask: (() -> Void)?

    private let log = Logger(subsystem: "com.spacedive.app", category: "agent")
    private let overlay = Overlay()
    private let cloud = CloudIndicator()
    private var pausedByUser = false
    private var liveReplyPending = false
    private let audio = AudioIO()
    private let wake = WakeListener()
    private lazy var toolbox = Toolbox(overlay: overlay)

    private var client: LiveClient?
    private var resumeHandle: String?
    /// The last few exchanges, for connections that can't be resumed. Kept in memory only.
    private var history: [Exchange] = []
    private var startedFresh = true
    private var failedAttempts = 0
    private var reconnectTask: Task<Void, Never>?
    private var reconnectWhenIdle = false
    private var activity: NSObjectProtocol?
    private var hangUpAfterReply = false
    /// What the current connection answers with.
    private var output = OutputModality.audio
    /// Set once Gemini turns TEXT down, so it is asked only once per launch.
    private var textRefused = false

    private var queue: [[ToolCall]] = []
    private var running: [ToolCall] = []
    private var worker: Task<Void, Never>?
    private var cancelledCalls: Set<String> = []
    /// From the first tool call to the end of the model's turn, thinking in between included.
    private var taskRunning = false
    /// The task has used the mouse or keyboard, not just looked or pointed.
    private var usedHands = false
    private var halt = Halt()
    private var takeover = Takeover()

    @Published private(set) var holdToTalk = Settings.holdToTalk
    @Published private(set) var recording = false
    private var talkKey: HotKey?
    private var held: HeldCapture?
    private var releaseWatch: Task<Void, Never>?
    private var idleClock: Timer?
    private var lastBusySound = -Double.infinity
    private var busy: Bool {
        worker != nil || taskRunning || !queue.isEmpty || typedText != nil || (client?.planner?.stage ?? .idle) != .idle
    }

    private var gate = MicGate()
    private var speechConfirmed = false
    private var micMonitor: Task<Void, Never>?
    private var lastChunkAt = 0.0
    @Published private(set) var micLevel: Float = 0
    @Published private(set) var micStatus = "Starting mic…"
    private var missingAudio = false
    private var lastSignalAt = 0.0
    /// Mic audio waiting for the connection to come up.
    private var pending: [MicGate.Action] = []
    private var capturing = false
    /// The last picture sent on the video stream of this connection.
    private var sentFingerprint: [UInt8] = []
    private var lastFrameAt = Date.distantPast
    private var lastSpeechAt = Date.distantPast

    private var escapeMonitor: Any?
    private var mouseMonitor: Any?
    /// Stands in for the mic's clock while it is off.
    private var quietTimer: Timer?
    /// This call was started by saying the name.
    private var wasCalled = false
    /// Typed while the connection wasn't up yet.
    private var typedText: String?

    private var heardIsOld = true
    private var saidIsOld = true
    private var announceReady = false

    init() {
        audio.onChunk = { [weak self] pcm, detector in
            MainActor.assumeIsolated { self?.heard(pcm, detector) }
        }
        wake.onWake = { [weak self] audio in self?.answer(audio) }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.isWaiting { return self.waitForWakeWord() }
                guard self.phase == .ready || self.phase == .connecting else { return }
                if !self.quiet && !self.holdToTalk { self.startMic() }
                self.connect()
            }
        }
    }

    // MARK: Lifecycle

    /// Starts a call. `announce` says so under the cursor once it is up, for the first run.
    func start(announce: Bool = false) {
        guard Settings.configured else { return }
        stop()
        pausedByUser = false
        announceReady = announce
        watchUser()
        if !holdToTalk { startMic() }
        stayAwake()
        failedAttempts = 0
        connect()
    }

    func setHoldToTalk(_ enabled: Bool) {
        guard enabled != holdToTalk else { return }
        resetInput()
        pausedByUser = false
        holdToTalk = enabled
        Settings.holdToTalk = enabled
        if isWaiting { waitForWakeWord() }
        if isOnCall && !quiet {
            if enabled { configureShortcut() } else { startMic() }
        }
        updateMood()
    }

    private func configureShortcut() {
        guard holdToTalk, !quiet, phase == .ready, talkKey == nil else { return }
        talkKey = HotKey.talk { [weak self] pressed in
            MainActor.assumeIsolated {
                if pressed { self?.beginRecording() } else { self?.endRecording(send: true) }
            }
        }
        // Keep Gemini's connection clock running without opening the microphone.
        idleClock?.invalidate()
        let clock = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.recording else { return }
                self.reconnectIfDue()
                if self.client?.planner == nil, !self.busy,
                   self.gate.pass(Data(count: 32000), isSound: false) == .keepAlive { self.transmit(.keepAlive) }
            }
        }
        RunLoop.main.add(clock, forMode: .common)
        idleClock = clock
        updateMood()
    }

    private func beginRecording() {
        guard holdToTalk, !quiet, !recording, phase == .ready, !busy else { return }
        held = HeldCapture()
        pausedByUser = false
        recording = true
        startMic()
        updateMood()
        // Carbon may deliver the number-key release later than the modifier release.
        releaseWatch = Task { [weak self] in
            var commandWasDown = NSEvent.modifierFlags.contains(.command)
            // Some keyboards miss the Carbon release when modifiers change.
            // Only rely on key state if macOS actually reported a down edge.
            var oneWasDown = false
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, let self, self.recording else { return }
                let down = NSEvent.modifierFlags.contains(.command)
                if down { commandWasDown = true }
                let oneDown = HotKey.oneDown
                if oneDown { oneWasDown = true }
                if (commandWasDown && !down) || (oneWasDown && !oneDown) {
                    self.endRecording(send: true)
                    return
                }
            }
        }
    }

    private func endRecording(send: Bool) {
        guard recording else { return }
        recording = false
        var utterance = held?.close() ?? HeldSpeech()
        held = nil
        releaseWatch?.cancel()
        micMonitor?.cancel()
        audio.stop()
        micLevel = 0
        lastSpeechAt = .distantPast
        defer { updateMood() }
        guard send, phase == .ready, !busy else { return }
        let count = utterance.count
        guard let samples = utterance.take() else {
            let message: String
            if count == 0 { message = "Нет данных с микрофона. Проверь вход в настройках звука." }
            else if count <= 3200 { message = "Запись слишком короткая. Удерживай ⌘1 до конца фразы." }
            else { message = "Микрофон передал тишину. Проверь выбранный вход и громкость." }
            overlay.showCaption(message, for: 5)
            return
        }
        halt.end()
        if let planner = client?.planner {
            planner.start(nil, audio: samples, explicit: true)
        } else {
            for offset in stride(from: 0, to: samples.count, by: 3200) {
                client?.sendAudio(samples.subdata(in: offset..<min(offset + 3200, samples.count)))
            }
            client?.endAudioStream()
        }
    }

    private func resetInput() {
        endRecording(send: false)
        idleClock?.invalidate()
        idleClock = nil
        talkKey = nil
        micMonitor?.cancel()
        audio.stop()
        micLevel = 0
        client?.planner?.pcm.removeAll()
        gate = MicGate(tail: client?.planner == nil ? 2 : 0.8)
        pending = []
        speechConfirmed = false
        lastSpeechAt = .distantPast
        lastBusySound = -.infinity
    }

    private func startMic() {
        micMonitor?.cancel()
        missingAudio = false
        lastChunkAt = 0
        lastSignalAt = Self.now
        micMonitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self, self.isOnCall, !self.quiet else { return }
                let missing = Self.now - self.lastChunkAt >= 3
                if missing && !self.missingAudio {
                    self.micLevel = 0
                    self.overlay.showCaption("No microphone data. Check System Settings → Sound → Input.", for: 6)
                }
                self.missingAudio = missing
                self.updateMood()
            }
        }
        audio.start(capture: held) { [weak self] error in self?.fail("Microphone problem: \(error.localizedDescription)") }
    }

    /// Everything off, the mic included.
    func stop() {
        reconnectTask?.cancel()
        dropConnection()
        audio.stop()
        endQuiet()
        typedText = nil
        overlay.hide()
        wake.reset()
        gate = MicGate()
        micMonitor?.cancel()
        micLevel = 0
        speechConfirmed = false
        lastSpeechAt = .distantPast
        pending = []
        wasCalled = false
        // The next call is a new conversation. What was open or said in this one may no longer hold.
        resumeHandle = nil
        history = []
        (heardText, saidText) = ("", "")
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        phase = .off
    }

    /// Keeps macOS from napping a windowless app while it listens.
    private func stayAwake() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Listening")
    }

    // MARK: Hanging up and waking

    /// Ends the call but keeps the app around. The mic goes off with it, unless the user
    /// turned on the wake word.
    func hangUp() {
        log.info("hung up")
        stop()
        phase = .disconnected
        waitForWakeWord()
    }

    func wakeWordChanged() {
        if isWaiting {
            waitForWakeWord()
        } else if Settings.wakeWord, !wake.isUsable, !WakeListener.isDenied {
            WakeListener.askPermission {}
        }
    }

    private func waitForWakeWord() {
        wake.reset()
        guard !holdToTalk, Settings.wakeWord else { return audio.stop() }
        guard wake.isUsable else {
            audio.stop()
            if !WakeListener.isDenied {
                WakeListener.askPermission { [weak self] in
                    guard let self, self.isWaiting, self.wake.isUsable else { return }
                    self.waitForWakeWord()
                }
            }
            return
        }
        stayAwake()
        audio.start { [weak self] error in
            self?.log.error("wake word mic: \(error.localizedDescription, privacy: .public)")
            // Most likely another app or a device change got in the way.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                guard let self, self.isWaiting else { return }
                self.waitForWakeWord()
            }
        }
    }

    /// The user said the name. The mic keeps running, and what they said goes out first.
    private func answer(_ spoken: [Data]) {
        guard isWaiting, !holdToTalk else { return }
        log.info("woken up")
        gate = wake.gate
        speechConfirmed = true
        pending = [.send(spoken)]
        // Recognized only after the user went quiet, so no pause will follow from the mic.
        // The server needs to hear one, or it waits for the end of the sentence forever.
        if !gate.isOpen { pending += [.send([Data(count: 32000)]), .endStream] }
        pausedByUser = false
        wasCalled = true
        watchUser()
        // The one that heard the name listens on until this one is ready.
        startMic()
        failedAttempts = 0
        connect()
    }

    /// Esc or reaching for the mouse stops whatever is running, except when Spacedive did it
    /// itself. Installed on start: a monitor added before Accessibility is granted stays deaf.
    private func watchUser() {
        if mouseMonitor == nil {
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                guard let cg = event.cgEvent,
                      cg.getIntegerValueField(.eventSourceUserData) != Computer.eventTag,
                      cg.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) else { return }
                MainActor.assumeIsolated { self?.userUsedMouse(event) }
            }
        }
        guard escapeMonitor == nil else { return }
        escapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53,
                  event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Computer.eventTag else { return }
            MainActor.assumeIsolated { self?.interruptByUser(.escape) }
        }
    }

    private func userUsedMouse(_ event: NSEvent) {
        let isMove = event.type == .mouseMoved || event.type == .leftMouseDragged
        if isMove, let point = event.cgEvent?.location,
           toolbox.computer.mousePath.matches(point, at: event.timestamp) { return }
        let wantsMouse = !isMove || takeover.moved(x: event.deltaX, y: event.deltaY, at: event.timestamp)
        guard wantsMouse, taskRunning, halt.reason == nil,
              Takeover.isPossible(usedHands: usedHands, isWorking: worker != nil || !queue.isEmpty,
                                  isTalking: Date().timeIntervalSince(saidAt) < 1) else { return }
        log.info("user took the mouse")
        interruptByUser(.mouse)

    }

    // MARK: Typing

    /// The text box opened. What it says may change the task, and the keys must not mix.
    func pauseForTyping() {
        if recording || taskRunning || client?.planner != nil { interruptByUser(.typing) }
    }

    /// A typed request. One made while connecting goes out as soon as the call is up.
    func submit(_ text: String) {
        guard isOnCall else { return }
        endRecording(send: false)
        pausedByUser = false
        typedText = typedText.map { $0 + "\n" + text } ?? text
        updateMood()
        if phase == .ready { sendTyped() }
    }

    private func sendTyped() {
        let client = client
        Task {
            // A task stopped for this still has to report back first.
            await worker?.value
            await sendFrame()
            guard self.client === client, phase == .ready, let text = typedText else { return }
            typedText = nil
            halt.end()
            heardText = text
            heardIsOld = false
            liveReplyPending = client?.planner == nil
            client?.sendText(text)
            updateMood()
        }
    }

    func setQuiet(_ on: Bool) {
        guard isOnCall, on != quiet else { return }
        if on {
            resetInput()
            beQuiet()
        } else {
            endQuiet()
            pausedByUser = false
            if holdToTalk { configureShortcut() } else { startMic() }
        }
        saidIsOld = true
        updateMood()
    }

    private func beQuiet() {
        quiet = true
        // Silence keeps the connection alive and lets due reconnects happen, as the mic would.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.heard(Data(count: 32000), SpeechDetector()) }
        }
        RunLoop.main.add(timer, forMode: .common)
        quietTimer = timer
    }

    private func endQuiet() {
        quietTimer?.invalidate()
        quietTimer = nil
        quiet = false
    }

    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    // MARK: Voice and text

    private var wantedOutput: OutputModality { Settings.planner == .gemini && textRefused ? .audio : .text }

    private func dropConnection() {
        if holdToTalk { resetInput() }
        liveReplyPending = false
        client?.close()
        client = nil
        queue = []
        worker?.cancel()
        taskRunning = false
        halt = Halt()
        toolbox.computer.releaseAll()
        reconnectWhenIdle = false
        hangUpAfterReply = false
        // Whatever comes next is a new exchange, even if the last one was cut short.
        heardIsOld = true
        saidIsOld = true
    }

    private func connect() {
        guard Settings.configured else { return }
        let key = Settings.apiKey ?? ""
        reconnectTask?.cancel()
        dropConnection()
        phase = .connecting
        sentFingerprint = []
        output = wantedOutput
        startedFresh = resumeHandle == nil
        let client = LiveClient()
        self.client = client
        client.onEvent = { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
        client.connect(apiKey: key, output: output, voice: Settings.voice, tools: Toolbox.declarations, resumeHandle: resumeHandle)
    }

    private func fail(_ message: String) {
        stop()
        phase = .failed(message)
        waitForWakeWord()
        overlay.showCaption(message, for: 10)
    }

    private func connectionClosed(_ failure: LiveFailure) {
        let wasReady = phase == .ready
        log.error("session closed: \(failure.detail, privacy: .public)")
        dropConnection()
        if failure.kind == .modalityRefused, output == .text {
            // gemini-4-live answers only in audio today. Show the transcript of that instead.
            textRefused = true
            return connect()
        }
        if failure.needsUser {
            fail(failure.message)
            if failure.kind == .invalidKey { onKeyRejected?(failure.message) }
            return
        }
        // A stale resume handle fails setup; the next try starts a fresh conversation.
        if !wasReady { resumeHandle = nil }
        failedAttempts += 1
        if failure.kind == .unknown, failedAttempts >= 5 {
            fail(failure.detail.isEmpty ? "Gemini keeps closing the session. Check the key's plan in AI Studio." : failure.detail)
            return
        }
        phase = .connecting
        // The routine 10-minute reconnect takes a second and stays invisible; a call that
        // is really gone takes the pointer with it.
        if failedAttempts == 2 {
            overlay.hidePointer()
            overlay.showCaption(failure.message, for: 6)
        }
        let delay = failedAttempts == 1 ? 0.3 : min(30, pow(2, Double(failedAttempts - 1)))
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
            guard !Task.isCancelled else { return }
            self?.connect()
        }
    }

    private func reconnectIfDue() {
        guard reconnectWhenIdle, phase == .ready, !recording, worker == nil, queue.isEmpty,
              Date().timeIntervalSince(lastSpeechAt) > 2 else { return }
        connect()
    }

    // MARK: Events from Gemini

    private func handle(_ event: LiveEvent) {
        defer { updateMood() }
        switch event {
        case .ready:
            if let planner = client?.planner {
                gate.tail = 0.8
                planner.onStage = { [weak self] stage in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if stage == .transcribing {
                            self.overlay.showCaption(Settings.transcriber.rawValue + " · Transcribing…", for: 10)
                        }
                        self.updateMood()
                    }
                }
            }
            phase = .ready
            configureShortcut()
            overlay.show()
            if announceReady {
                announceReady = false
                overlay.showCaption(holdToTalk ? "Hold ⌘1 to speak. Release to send." : "Ready. Just talk to me. Esc stops me.", for: 5)
            }
            if startedFresh { client?.sendHistory(history) }
            if wasCalled, !wake.heardMore, Date().timeIntervalSince(lastSpeechAt) > 0.5 {
                // A name alone has no language, and from its sound Gemini picks one at random.
                pending = []
                client?.sendText("(The user called you by your name and is waiting. Say exactly \"Yes?\" and nothing else.)")
            }
            wasCalled = false
            wake.reset()
            if !pending.isEmpty {
                Task {
                    await sendFrame()
                    let waiting = pending
                    pending = []
                    waiting.forEach(transmit)
                }
            }
            if typedText != nil { sendTyped() }
            let current = client
            Task { [weak self] in
                // Only a connection that lasts clears the failure count, or a
                // session that dies right after setup would be retried at full speed.
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self, let current, self.client === current else { return }
                self.failedAttempts = 0
            }
        case .audio:
            liveReplyPending = true
        case .outputText(let text):
            if client?.planner == nil { liveReplyPending = true }
            saidText = saidIsOld ? text : saidText + text
            saidIsOld = false
            saidAt = Date()
            heardIsOld = true
            overlay.showCaption(saidText)
        case .inputText(let text):
            if client?.planner != nil {
                overlay.showCaption("“" + text + "”", for: 5)
            }
            heardText = heardIsOld ? text : heardText + text
            heardIsOld = false
            halt.heardWords(at: Self.now)
            // Speech too quiet for the local detector still deserves a fresh look.
            if worker == nil, Date().timeIntervalSince(lastFrameAt) > 2 { sendFrameSoon() }
        case .interrupted:
            liveReplyPending = false
            if worker == nil { taskRunning = false }
            overlay.hideCaption()
            saidIsOld = true
        case .turnComplete:
            liveReplyPending = false
            if !saidIsOld {
                history = (history + [Exchange(heard: heardText, said: saidText)]).suffix(12)
            }
            saidIsOld = true
            heardIsOld = true
            if client?.planner != nil { taskRunning = false }
            if worker == nil, queue.isEmpty {
                taskRunning = false
                halt.end()
                // The model can forget a key_up or mouse_up, and Cmd would stay down for the user.
                toolbox.computer.releaseAll()
            }
            overlay.hideCaption(after: min(15, 3 + Double(saidText.count) * 0.05))
            if hangUpAfterReply { finishCall() }
        case .toolCalls(let calls):
            saidIsOld = true
            heardIsOld = true
            if !taskRunning {
                taskRunning = true
                usedHands = false
                takeover.taskStarted(at: Self.now)
            }
            queue.append(calls)
            runNext()
        case .toolCallsCancelled(let ids):
            liveReplyPending = false
            cancelledCalls.formUnion(ids)
            worker?.cancel()
            taskRunning = false
            hangUpAfterReply = false
        case .resumeHandle(let handle):
            resumeHandle = handle
        case .goAway:
            reconnectWhenIdle = true
        case .closed(let failure):
            connectionClosed(failure)
        }
    }

    // MARK: Microphone and screen

    private func heard(_ pcm: Data, _ detector: SpeechDetector) {
        if isWaiting {
            if !holdToTalk { wake.hear(pcm, isSound: detector.isSound) }
            return
        }
        guard phase == .ready || phase == .connecting else { return }
        if !quiet {
            lastChunkAt = Self.now
            if detector.level > 0 { lastSignalAt = lastChunkAt }
            missingAudio = false
            micLevel = audio.level
        }
        if holdToTalk {
            guard recording, !quiet else {
                if quiet, client?.planner == nil, gate.pass(pcm, isSound: false) == .keepAlive { transmit(.keepAlive) }
                reconnectIfDue()
                return
            }
            if !capturing && detector.level > 0.0002 { sendFrameSoon() }
            if held?.full == true {
                endRecording(send: false)
                overlay.showCaption("Recording stopped at two minutes. Please use a shorter command.", for: 5)
            }
            updateMood()
            return
        }
        // Never let room noise replace an active request. Wait for a pause
        // before arming again if someone was talking while the agent worked.
        if busy || Self.now - lastBusySound < 0.6 {
            if detector.isSound { lastBusySound = Self.now }
            gate = MicGate(tail: client?.planner == nil ? 2 : 0.8)
            speechConfirmed = false
            client?.planner?.pcm.removeAll()
            updateMood()
            reconnectIfDue()
            return
        }
        if wasCalled { wake.hear(pcm, isSound: detector.isSound) }
        if detector.isSpeech { speechConfirmed = true; pausedByUser = false }
        let action = gate.pass(pcm, isSound: detector.isSound)
        if phase == .ready, pending.isEmpty {
            transmit(action)
        } else if action != .nothing, action != .keepAlive, pending.count < 300 {
            // Still connecting: hold on to what the user is saying.
            pending.append(action)
        }
        if detector.isSpeech {
            lastSpeechAt = Date()
            halt.userIsSpeaking()
            // Screenshots go out only while someone talks and after actions, not
            // around the clock: cheaper, and the idle screen stays private.
            if worker == nil { sendFrameSoon() }
        }
        updateMood()
        reconnectIfDue()
    }

    private func transmit(_ action: MicGate.Action) {
        switch action {
        case .send(let chunks):
            chunks.forEach { client?.sendAudio($0) }
            // Bound this turn even if continuous background sound masks every pause.
            if let planner = client?.planner, planner.pcm.count >= 30 * 32000 {
                gate = MicGate(tail: 0.8)
                transmit(.endStream)
            }
        case .endStream:
            defer { speechConfirmed = false }
            // A single transient must not cancel an in-flight model request.
            if let planner = client?.planner, !speechConfirmed {
                planner.pcm.removeAll()
                return
            }
            client?.endAudioStream()
        case .keepAlive:
            guard Settings.planner == .gemini else { return }
            client?.sendAudio(Data(count: 3200))
            client?.endAudioStream()
        case .nothing: break
        }
    }

    private func sendFrameSoon() {
        guard phase == .ready, !capturing, Date().timeIntervalSince(lastFrameAt) >= 1 else { return }
        Task { await sendFrame() }
    }

    private func sendFrame() async {
        capturing = true
        defer { capturing = false }
        // A tool call that started meanwhile brings its own, newer screenshot.
        guard let frame = try? await Screen.capture(), worker == nil else { return }
        toolbox.bounds = frame.bounds
        lastFrameAt = Date()
        // The same picture again would only add tokens that every later turn pays for.
        let fingerprint = frame.fingerprint
        guard Frame.changed(fingerprint, sentFingerprint) else { return }
        sentFingerprint = fingerprint
        if let jpeg = try? frame.jpeg() { client?.sendFrame(jpeg) }
    }

    // MARK: Tool calls

    private func runNext() {
        guard worker == nil, !queue.isEmpty, let client else { return }
        let calls = queue.removeFirst()
        running = calls
        worker = Task { [weak self] in
            await self?.run(calls, for: client)
            self?.running = []
            self?.worker = nil
            self?.updateMood()
            self?.runNext()
        }
        updateMood()
    }

    private func run(_ calls: [ToolCall], for client: LiveClient) async {
        let ids = calls.map(\.id)
        var isStopped: Bool { ids.contains { halt.reason(for: $0) != nil } }
        if !isStopped {
            onTask?()
            if calls.contains(where: { !Toolbox.handsOff.contains($0.name) }) { usedHands = true }
        }
        let began = Date()
        var responses: [ToolResponse] = []
        var lastTried: ToolCall?
        var hasFailed = false
        for call in calls {
            log.info("tool \(call.name, privacy: .public)")
            if call.name == Toolbox.endCall {
                hangUpAfterReply = true
                responses.append(ToolResponse(id: call.id, name: call.name, body: ["result": "Hanging up now. If you already said goodbye, say nothing more."]))
                continue
            }
            var body: [String: Any]
            do {
                try Task.checkCancellation()
                if halt.reason(for: call.id) != nil { throw CancellationError() }
                // It would hit whatever is there instead, like typing into the wrong app.
                if hasFailed { throw ActionError("Not done, because the step before it failed.") }
                lastTried = call
                body = try await toolbox.run(call)
            } catch is CancellationError {
                toolbox.computer.releaseAll()
                body = ["error": "Cancelled"]
            } catch {
                body = ["error": error.localizedDescription]
                hasFailed = true
            }
            responses.append(ToolResponse(id: call.id, name: call.name, body: body))
        }

        if !Task.isCancelled, !isStopped, let lastTried, let last = calls.last, !Toolbox.changesNothing.contains(last.name) {
            do {
                let (frame, facts) = try await toolbox.observe(after: lastTried)
                lastFrameAt = Date()
                responses[responses.count - 1].screenshot = try frame.jpeg()
                if !facts.isEmpty { responses[responses.count - 1].body["screen"] = facts }
            } catch {
                responses[responses.count - 1].body["screenshot"] = "unavailable: \(error.localizedDescription)"
            }
        }

        defer { halt.answered(ids) }
        guard self.client === client else { return }
        var wanted = responses.filter { !cancelledCalls.contains($0.id) }
        cancelledCalls.subtract(ids)
        guard !wanted.isEmpty else { return }
        for i in wanted.indices {
            if let reason = halt.reason(for: wanted[i].id) { wanted[i].body["error"] = reason.rawValue }
        }
        // Keeps the reply in the user's language, and the request in view when a long task
        // pushes the original out of the compressed context.
        if !heardText.isEmpty { wanted[wanted.count - 1].body["user_said"] = heardText }
        log.info("took \(Date().timeIntervalSince(began), format: .fixed(precision: 2), privacy: .public) s")
        client.sendToolResponses(wanted)
        if hangUpAfterReply {
            // In case no goodbye comes.
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard let self, self.client === client, self.hangUpAfterReply else { return }
                self.finishCall()
            }
        }
    }

    private func finishCall() {
        hangUpAfterReply = false
        let current = client
        Task { [weak self] in
            guard let self, let current, self.client === current else { return }
            self.hangUp()
        }
    }

    private func interruptByUser(_ reason: Halt.Reason) {
        if busy || recording || liveReplyPending { pausedByUser = true }
        liveReplyPending = false
        defer { updateMood() }
        endRecording(send: false)
        client?.planner?.cancel()
        if taskRunning {
            halt.stop(reason, calls: (running + queue.joined()).map(\.id), at: Self.now)
            worker?.cancel()
            if client?.planner != nil {
                queue.removeAll()
                taskRunning = false
                hangUpAfterReply = false
                toolbox.computer.releaseAll()
            }
        }
        guard reason.silences else { return }
        overlay.hideCaption()
    }

    private func updateMood() {
        let stage = client?.planner?.stage ?? .idle
        let hearing = !quiet && !missingAudio && !busy &&
            (holdToTalk ? recording : gate.isOpen || Date().timeIntervalSince(lastSpeechAt) < 0.6)
        let monitoring = !holdToTalk && !quiet && !missingAudio && lastChunkAt > 0 && !busy
        let feedback = Overlay.Feedback(ready: phase == .ready, hearing: hearing, stage: stage,
                                        acting: busy, monitorInput: monitoring)
        overlay.display(feedback, level: CGFloat(micLevel))
        cloud.display(phase == .off ? nil : CloudStatus.resolve(
            ready: phase == .ready, busy: busy || liveReplyPending,
            listening: !pausedByUser && !quiet && !missingAudio && (!holdToTalk || recording)))
        let status: String
        switch feedback.mood {
        case .offline: status = "Disconnected"
        case .working:
            status = worker != nil ? "Working…" : stage == .transcribing ? "Transcribing…" : "Thinking…"
        case .hearing: status = "Hearing you…"
        case .listening:
            if quiet { status = "Mic off" }
            else if holdToTalk && !recording { status = talkKey == nil ? "⌘1 unavailable" : "Hold ⌘1 to talk" }
            else if missingAudio { status = "No mic data" }
            else if lastChunkAt == 0 { status = "Starting mic…" }
            else if Self.now - lastSignalAt > 4 { status = "No input signal" }
            else { status = "Listening" }
        }
        if micStatus != status { micStatus = status }
    }
}
