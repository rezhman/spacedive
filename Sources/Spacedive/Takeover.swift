import Foundation

/// Tells a user reaching for the mouse from a nudge of the desk. Fed only with the real
/// mouse; the events Spacedive posts are tagged and left out.
struct Takeover {
    /// Points from where the movement began. The net distance, so a jittery sensor never adds up to it.
    private static let distance = 40.0
    /// Movement after a pause this long is a new one.
    private static let pause = 0.3
    /// People often still move the mouse while asking for something. That isn't taking over.
    private static let grace = 1.0

    private var offset = (x: 0.0, y: 0.0)
    private var lastMove = -Double.infinity
    private var countsFrom = -Double.infinity

    mutating func taskStarted(at now: Double) {
        offset = (0, 0)
        countsFrom = now - lastMove < Self.pause ? now + Self.grace : now
    }

    /// True when this movement means the user wants the mouse.
    mutating func moved(x: Double, y: Double, at now: Double) -> Bool {
        if now - lastMove > Self.pause { offset = (0, 0) }
        lastMove = now
        guard now >= countsFrom else { return false }
        offset = (offset.x + x, offset.y + y)
        return (offset.x * offset.x + offset.y * offset.y).squareRoot() >= Self.distance
    }

    /// Whether there is anything to take over. Pointing something out or explaining it leaves the
    /// mouse to the user.
    static func isPossible(usedHands: Bool, isWorking: Bool, isTalking: Bool) -> Bool {
        usedHands && (isWorking || !isTalking)
    }
}

/// Keeps a stopped task stopped until the user asks for something new.
struct Halt {
    /// Why, in words for the model.
    enum Reason: String {
        case escape = "The user pressed Esc to stop you. Stop and wait for them."
        case mouse = "The user took the mouse. Stop, leave the screen to them and say nothing until they ask for something."
        case typing = "The user stopped you to type something. Say nothing and wait for it."

        /// Only Esc means "be quiet". Otherwise the hands stop and the sentence is finished,
        /// because a voice that breaks off sounds like a fault.
        var silences: Bool { self == .escape }
    }

    /// The transcript of what the user said before the stop can trail in for this long.
    private static let transcriptDelay = 3.0

    private(set) var reason: Reason?
    private var stoppedAt = 0.0
    private var userSpoke = false
    /// Calls that were running or lined up at the time. They stay stopped whatever comes next.
    private var calls: [String: Reason] = [:]

    mutating func stop(_ reason: Reason, calls ids: [String], at now: Double) {
        (self.reason, stoppedAt, userSpoke) = (reason, now, false)
        for id in ids { calls[id] = reason }
    }

    /// The mic picked up speech.
    mutating func userIsSpeaking() { if reason != nil { userSpoke = true } }

    /// Words arrived. Only ones spoken after the stop are a new request.
    mutating func heardWords(at now: Double) {
        if userSpoke || now - stoppedAt > Self.transcriptDelay { reason = nil }
    }

    /// The model has answered to the stop, or the user typed something new.
    mutating func end() { reason = nil }

    func reason(for call: String) -> Reason? { calls[call] ?? reason }
    mutating func answered(_ ids: [String]) { ids.forEach { calls[$0] = nil } }
}


/// WindowServer may coalesce pointer moves and lose the custom event tag.
/// Match only recent locations from the agent's path, never a physical click.
struct MousePath {
    private var points: [(point: CGPoint, time: Double)] = []

    mutating func record(_ point: CGPoint, at now: Double) {
        points.removeAll { now - $0.time > 0.12 }
        points.append((point, now))
    }

    func matches(_ point: CGPoint, at now: Double) -> Bool {
        points.contains {
            (0...0.12).contains(now - $0.time) &&
            hypot(point.x - $0.point.x, point.y - $0.point.y) < 2
        }
    }
}
