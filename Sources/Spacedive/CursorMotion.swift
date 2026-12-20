import AppKit
import QuartzCore

struct CursorMotion {
    let duration: Double
    let distance: Double

    init(_ d: Double) {
        distance = d
        switch d {
        case ...0: duration = 0
        case ...80: duration = 0.08 + 0.04 * d / 80
        case ..<200: duration = 0.15 + 0.07 * (d - 80) / 120
        case ...600: duration = 0.25 + 0.10 * (d - 200) / 400
        default: duration = 0.35 + 0.15 * min(1, (d - 600) / 1000)
        }
    }

    func fraction(_ t: Double) -> Double {
        if distance <= 80 { return 1 - pow(1 - t, 3) }
        if distance < 200 { return t * t * (3 - 2 * t) }
        return t * t * t * (10 + t * (6 * t - 15))
    }

    /// Sample a short section of the same trajectory, shortening at both ends.
    func ribbon(at t: Double) -> (head: Double, length: Double, bend: Double, opacity: Double) {
        let head = fraction(t)
        let extended = distance > 600
        let lag = extended ? 0.26 : 0.21
        let span = max(0, head - fraction(max(0, t - lag))) * distance
        let limit = extended ? 420.0 : 200.0
        let length = limit * tanh(span / limit)
        let fade = max(0, sin(.pi * t))
        let bend = min(length * 0.14, extended ? 32 : 16) * fade
        return (head, length, bend, min(1, length / 36) * fade)
    }

}

/// A curved, tapering ribbon follows the pointer without changing hit testing.
@MainActor final class GenieTrail: NSView {
    private let panel: NSPanel
    private let motion: CursorMotion
    private let origin: CGPoint
    private let delta: CGPoint
    private let ribbons = [CAShapeLayer(), CAShapeLayer(), CAShapeLayer()]

    init(from start: CGPoint, to end: CGPoint, motion: CursorMotion) {
        let rect = Screen.toAppKit(CGRect(origin: start, size: .zero).union(CGRect(origin: end, size: .zero))).insetBy(dx: -52, dy: -52)
        panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.motion = motion
        origin = CGPoint(x: start.x - rect.minX, y: CGDisplayBounds(CGMainDisplayID()).height - start.y - rect.minY)
        delta = CGPoint(x: end.x - start.x, y: start.y - end.y)
        super.init(frame: CGRect(origin: .zero, size: rect.size))
        wantsLayer = true
        for (index, ribbon) in ribbons.enumerated() {
            ribbon.frame = bounds
            ribbon.fillColor = [NSColor.systemPurple, .systemIndigo, .systemCyan][index].cgColor
            layer?.addSublayer(ribbon)
        }
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = self
        panel.orderFrontRegardless()
    }

    required init?(coder: NSCoder) { nil }
    func finish() { panel.orderOut(nil); panel.contentView = nil }

    func update(_ t: Double) {
        let shape = motion.ribbon(at: t)
        let dx = delta.x / motion.distance
        let dy = delta.y / motion.distance
        let tip = CGPoint(x: origin.x + delta.x * shape.head, y: origin.y + delta.y * shape.head)
        func point(_ u: Double, _ offset: Double) -> CGPoint {
            let back = shape.length * (1 - u)
            return CGPoint(x: tip.x - dx * back - dy * offset, y: tip.y - dy * back + dx * offset)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for (index, ribbon) in ribbons.enumerated() {
            let width = min(shape.length * 0.09, motion.distance > 600 ? 16 : 11) * [1.0, 0.63, 0.3][index]
            let path = CGMutablePath()
            path.move(to: point(0, 0))
            path.addCurve(to: tip, control1: point(0.27, shape.bend + width),
                          control2: point(0.65, width * 0.28))
            path.addCurve(to: point(0, 0), control1: point(0.65, -width * 0.28),
                          control2: point(0.27, shape.bend - width))
            path.closeSubpath()
            ribbon.path = path
            ribbon.opacity = Float(shape.opacity) * [0.2, 0.35, 0.68][index]
        }
    }
}
