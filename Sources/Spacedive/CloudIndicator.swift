import AppKit
import QuartzCore
import SwiftUI

enum CloudStatus: String {
    case listening = "Listening"
    case working = "working"
    case paused = "Pause"

    static func resolve(ready: Bool, busy: Bool, listening: Bool) -> Self {
        guard ready else { return .paused }
        if busy { return .working }
        return listening ? .listening : .paused
    }
}

@MainActor final class CloudIndicator: NSObject, ObservableObject {
    @Published private(set) var status = CloudStatus.paused
    nonisolated static let size = CGSize(width: 132, height: 106)
    private lazy var panel = Overlay.panel(CloudView(model: self), size: Self.size)
    private var shown = false

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(place),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    func display(_ next: CloudStatus?) {
        guard let next else {
            if shown {
                shown = false
                panel.orderOut(nil)
                status = .paused
            }
            return
        }
        if next != status { status = next }
        guard !shown else { return }
        shown = true
        place()
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            panel.animator().alphaValue = 1
        }
    }

    nonisolated static func origin(frame: CGRect, visibleTop: CGFloat, inset: CGFloat,
                                   left: CGRect?, right: CGRect?) -> CGPoint {
        let center: CGFloat
        if let left, let right, left.maxX < right.minX {
            center = (left.maxX + right.minX) / 2
        } else {
            center = frame.midX
        }
        let top = min(visibleTop, frame.maxY - inset)
        return CGPoint(x: (center - size.width / 2).rounded(), y: (top - size.height).rounded(.down))
    }

    @objc private func place() {
        guard shown, let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 })
            ?? NSScreen.screens.first else { return }
        panel.setFrameOrigin(Self.origin(frame: screen.frame, visibleTop: screen.visibleFrame.maxY,
            inset: screen.safeAreaInsets.top, left: screen.auxiliaryTopLeftArea, right: screen.auxiliaryTopRightArea))
    }
}

private struct CloudView: View {
    @ObservedObject var model: CloudIndicator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            CloudImage(moving: model.status == .working && !reduceMotion)
                .frame(width: 82, height: 74)
            Text(model.status.rawValue)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .contentTransition(.opacity)
                .frame(width: 78, height: 23)
                .background(.black.opacity(0.65), in: Capsule())
                .overlay(Capsule().strokeBorder(.white, lineWidth: 1.2))
                .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                .animation(.easeInOut(duration: 0.2), value: model.status)
        }
        .frame(width: CloudIndicator.size.width, height: CloudIndicator.size.height, alignment: .top)
        .allowsHitTesting(false)
    }
}

private struct CloudImage: NSViewRepresentable {
    let moving: Bool
    func makeNSView(context: Context) -> CloudCanvas { CloudCanvas(frame: .zero) }
    func updateNSView(_ view: CloudCanvas, context: Context) { view.animate(moving) }
}

private final class CloudCanvas: NSView {
    private let cloud = CALayer()
    private var moving = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let resource = Bundle.main.url(forResource: "spacedive_skydive", withExtension: "png")
        let file = resource ?? URL(fileURLWithPath: "scripts/spacedive_skydive.png")
        let image = NSImage(contentsOf: file) ?? NSImage(systemSymbolName: "cloud.fill", accessibilityDescription: nil)
        cloud.contents = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        cloud.contentsGravity = .resizeAspect
        cloud.minificationFilter = .trilinear
        cloud.bounds = CGRect(x: 0, y: 0, width: 58, height: 58)
        cloud.position = CGPoint(x: 41, y: 37)
        cloud.shadowOpacity = 0.20
        cloud.shadowRadius = 3
        cloud.shadowOffset = CGSize(width: 0, height: -2)
        layer?.addSublayer(cloud)
    }

    required init?(coder: NSCoder) { nil }

    func animate(_ active: Bool) {
        // Audio and tool updates arrive many times per turn. Shake only on entry.
        guard active != moving else { return }
        moving = active
        let current = cloud.presentation()?.transform ?? CATransform3DIdentity
        cloud.removeAllAnimations()
        guard active else {
            let settle = CABasicAnimation(keyPath: "transform")
            settle.fromValue = NSValue(caTransform3D: current)
            settle.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            settle.timingFunction = CAMediaTimingFunction(name: .easeOut)
            settle.duration = 0.28
            cloud.add(settle, forKey: "settle")
            return
        }
        let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
        shake.values = [Double(current.m41), -3.2, 3.2, -2.3, 1.4, -0.6, 0]
        shake.isAdditive = true
        shake.calculationMode = .cubic
        shake.duration = 0.46
        cloud.add(shake, forKey: "start")
        let float = CAKeyframeAnimation(keyPath: "transform.translation.y")
        float.isAdditive = true
        float.values = [0, 3.5, 0, -3.5, 0]
        float.calculationMode = .cubic
        float.beginTime = cloud.convertTime(CACurrentMediaTime(), from: nil) + shake.duration
        float.duration = 2.4
        float.repeatCount = .infinity
        cloud.add(float, forKey: "float")
    }
}
