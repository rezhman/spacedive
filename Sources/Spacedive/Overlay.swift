import AppKit
import SwiftUI

/// The Spacedive pointer that follows the mouse, the caption under it, and highlights.
/// None of these windows take clicks or focus, and screenshots leave them out.
@MainActor
final class Overlay {
    enum Mood { case offline, listening, hearing, working }

    private let pointerModel = PointerModel()
    private lazy var pointer = Self.panel(PointerView(model: pointerModel), size: CGSize(width: 72, height: 48))
    private let captionModel = CaptionModel()
    private var caption: NSPanel?
    private var highlightPanel: NSPanel?
    private var timer: Timer?
    private var position: CGPoint?
    private var lastStep = 0.0
    private(set) var showsPointer = false
    private var hideCaptionTask: Task<Void, Never>?
    private var hideHighlightTask: Task<Void, Never>?

    struct Feedback: Equatable {
        let mood: Mood
        let bars: Bool

        init(ready: Bool, hearing: Bool, stage: OpenAIPlanner.Stage, acting: Bool,
             monitorInput: Bool = false) {
            bars = ready && (hearing || (monitorInput && stage == .idle && !acting))
            if !ready { mood = .offline }
            else if acting || stage != .idle { mood = .working }
            else { mood = hearing ? .hearing : .listening }
        }
    }

    func display(_ feedback: Feedback, level: CGFloat) {
        if pointerModel.feedback != feedback { pointerModel.feedback = feedback }
        if feedback.bars { pointerModel.push(level) }
        else if pointerModel.levels != [0, 0, 0, 0] { pointerModel.levels = [0, 0, 0, 0] }
    }

    /// Puts the pointer on screen. Only while a call is up.
    func show() {
        startFollowing()
        pointer.orderFrontRegardless()
        showsPointer = true
    }

    /// Takes the pointer away; a caption explaining why may stay.
    func hidePointer() {
        showsPointer = false
        pointer.orderOut(nil)
        if caption == nil { stopFollowing() }
    }

    func hide() {
        hideCaption()
        hideHighlight()
        hidePointer()
    }

    private func startFollowing() {
        guard timer == nil else { return }
        follow()
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.follow() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopFollowing() {
        timer?.invalidate()
        timer = nil
        position = nil
    }

    private var automatic = false

    // The programmatic path is already eased. A second interpolation makes
    // the colored pointer lag behind its own trail.
    func trackMovement(_ point: CGPoint?) {
        automatic = point != nil
        guard let point, showsPointer else { return }
        let mouse = Screen.toAppKit(CGRect(origin: point, size: .zero)).origin
        follow(mouse: mouse, exact: true)
    }

    private func follow() {
        guard !automatic else { return }
        follow(mouse: NSEvent.mouseLocation, exact: false)
    }

    private func follow(mouse: CGPoint, exact: Bool) {
        let area = NSScreen.screens.first { $0.frame.contains(mouse) }?.frame
        let target = Self.origin(for: mouse, within: area)
        let current = position ?? target
        guard hypot(target.x - current.x, target.y - current.y) > 0.3 || position == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let part = exact ? 1 : Self.catchUp(after: now - lastStep)
        lastStep = now
        let next = CGPoint(x: current.x + (target.x - current.x) * part, y: current.y + (target.y - current.y) * part)
        position = next
        pointer.setFrameOrigin(next)
        placeCaption()
    }

    nonisolated static func origin(for mouse: CGPoint, within screen: CGRect?) -> CGPoint {
        var point = CGPoint(x: mouse.x + 8, y: mouse.y - 58)
        if let screen {
            point.x = min(point.x, screen.maxX - 72)
            point.y = max(point.y, screen.minY)
        }
        return point
    }

    /// How much of the distance to the mouse to cover. Goes by time, not by frames, or the pointer
    /// would fall behind whenever the Mac is busy and frames get dropped.
    static func catchUp(after seconds: Double) -> Double { 1 - exp(-min(max(seconds, 1 / 120), 0.2) / 0.025) }

    // MARK: Caption

    func showCaption(_ text: String, for seconds: Double? = nil) {
        hideCaptionTask?.cancel()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        startFollowing()
        captionModel.text = Self.tail(trimmed)
        let size = CaptionView.size(for: captionModel.text)
        let panel = caption ?? Self.panel(CaptionView(model: captionModel), size: size)
        panel.setContentSize(size)
        if caption == nil {
            caption = panel
            panel.alphaValue = 0
        }
        placeCaption()
        panel.orderFrontRegardless()
        Self.fade(panel, to: 1)
        if let seconds { hideCaption(after: seconds) }
    }

    func hideCaption(after seconds: Double = 0) {
        hideCaptionTask?.cancel()
        guard seconds > 0 else {
            if let caption { Self.fade(caption, to: 0) { caption.orderOut(nil) } }
            caption = nil
            if !showsPointer { stopFollowing() }
            return
        }
        hideCaptionTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            guard !Task.isCancelled else { return }
            self?.hideCaption()
        }
    }

    /// Under the pointer, flipped or shifted where the screen ends.
    private func placeCaption() {
        guard let caption, let position else { return }
        let size = caption.frame.size
        let mouse = NSEvent.mouseLocation
        let area = (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main)?.visibleFrame ?? .zero
        var origin = CGPoint(x: position.x, y: position.y - size.height + 22)
        if origin.y < area.minY { origin.y = mouse.y + 6 }
        origin.x = max(area.minX, min(origin.x, area.maxX - size.width))
        caption.setFrameOrigin(origin)
    }

    /// Long replies scroll: keep the most recent words.
    static func tail(_ text: String, limit: Int = 280) -> String {
        guard text.count > limit else { return text }
        let end = text.suffix(limit)
        return "…" + (end.firstIndex(of: " ").map { String(end[end.index(after: $0)...]) } ?? String(end))
    }

    // MARK: Highlight

    /// `rect` is in global top-left points.
    func highlight(_ rect: CGRect, label: String?) {
        hideHighlight()
        let frame = Screen.toAppKit(rect.insetBy(dx: -HighlightView.margin, dy: -HighlightView.margin))
        let panel = Self.panel(HighlightView(label: label), size: frame.size)
        panel.setFrameOrigin(frame.origin)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        Self.fade(panel, to: 1)
        highlightPanel = panel
        hideHighlightTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            self?.hideHighlight()
        }
    }

    func hideHighlight() {
        hideHighlightTask?.cancel()
        if let panel = highlightPanel { Self.fade(panel, to: 0) { panel.orderOut(nil) } }
        highlightPanel = nil
    }

    // MARK: Windows

    private static func fade(_ panel: NSPanel, to alpha: CGFloat, then done: (@MainActor () -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.18
            panel.animator().alphaValue = alpha
        }, completionHandler: { MainActor.assumeIsolated { done?() } })
    }

    static func panel<V: View>(_ view: V, size: CGSize) -> NSPanel {
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return panel
    }
}

// MARK: - Pointer

private final class PointerModel: ObservableObject {
    @Published var feedback = Overlay.Feedback(ready: false, hearing: false, stage: .idle, acting: false)
    @Published var levels: [CGFloat] = [0, 0, 0, 0]

    func push(_ level: CGFloat) {
        levels = Array(levels.dropFirst()) + [level]
    }
}

private struct PointerView: View {
    @ObservedObject var model: PointerModel

    private var colors: [Color] {
        switch model.feedback.mood {
        case .offline: return [Color(white: 0.62), Color(white: 0.42)]
        case .listening: return [Brand.cyan, Brand.blue]
        case .hearing: return [Color(red: 0.35, green: 0.95, blue: 0.75), Brand.cyan]
        case .working: return [Brand.violet, Color(red: 0.95, green: 0.40, blue: 0.85)]
        }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            PointerShape()
                .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(PointerShape().stroke(.white, style: StrokeStyle(lineWidth: 1.75, lineJoin: .round)))
                .frame(width: 19, height: 19)
                .shadow(color: .black.opacity(0.28), radius: 2.5, y: 1.5)
                .shadow(color: colors[1].opacity(model.feedback.mood == .offline ? 0 : 0.55), radius: 7)
                .offset(x: 14, y: 10)
            if model.feedback.bars {
                LevelBars(levels: model.levels)
                    .opacity(model.feedback.mood == .listening ? 0.72 : 1)
                    .offset(x: 35, y: 23)
                    .transition(.opacity)
            }
            if model.feedback.mood == .working {
                Spinner(color: Brand.violet)
                    .offset(x: 38, y: model.feedback.bars ? 3 : 23)
                    .transition(.opacity)
            }
        }
        .frame(width: 72, height: 48, alignment: .topLeading)
        .animation(.easeOut(duration: 0.12), value: model.feedback)
    }
}

private struct LevelBars: View {
    let levels: [CGFloat]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(levels.indices, id: \.self) { i in
                Capsule().fill(.white).frame(width: 2.5, height: 2 + 12 * levels[i])
            }
        }
        .frame(width: 24, height: 17)
        .background(Capsule().fill(.black.opacity(0.62)))
        .animation(.linear(duration: 0.035), value: levels)
    }
}

private struct Spinner: View {
    let color: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60)) { context in
            let cycle = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.8)
            Circle()
                .trim(from: 0, to: 0.72)
                .stroke(.white, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .frame(width: 10, height: 10)
                .rotationEffect(.degrees(cycle * 450))
                .transaction { $0.animation = nil }
                .padding(4)
                .background(Circle().fill(color))
        }
    }
}

// MARK: - Bubble

extension View {
    /// Dark in light mode too: these float over any app, and glass turns dark over a dark one
    /// while the text on it stays black.
    func bubble(cornerRadius: CGFloat) -> some View {
        background {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            shape.fill(Color(red: 0.07, green: 0.07, blue: 0.12).opacity(0.92))
                .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.28), .white.opacity(0.06)], startPoint: .top, endPoint: .bottom), lineWidth: 1))
                .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
        }
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - Caption

private final class CaptionModel: ObservableObject {
    @Published var text = ""
}

private struct CaptionView: View {
    @ObservedObject var model: CaptionModel

    /// Room around the bubble for its shadow.
    private static let margin: CGFloat = 14
    private static let padding = CGSize(width: 13, height: 9)
    private static let font = NSFont.systemFont(ofSize: 13, weight: .medium)

    /// Measured by hand: the window is sized to the text, so the text can't take its
    /// width from the window.
    static func size(for text: String) -> CGSize {
        let bounds = (text as NSString).boundingRect(with: CGSize(width: 290, height: CGFloat.infinity),
                                                     options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        return CGSize(width: ceil(bounds.width) + 2 + 2 * (padding.width + margin),
                      height: ceil(bounds.height) + 2 + 2 * (padding.height + margin))
    }

    var body: some View {
        Text(model.text)
            .font(Font(Self.font))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(.horizontal, Self.padding.width)
            .padding(.vertical, Self.padding.height)
            .bubble(cornerRadius: 15)
            .padding(Self.margin)
    }
}

// MARK: - Highlight

private struct HighlightView: View {
    static let margin: CGFloat = 40
    let label: String?
    @State private var settled = false

    var body: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .strokeBorder(Brand.gradient, lineWidth: 3)
            .shadow(color: Brand.blue.opacity(0.8), radius: 9)
            .padding(Self.margin - 7)
            .scaleEffect(settled ? 1 : 1.12)
            .overlay(alignment: .top) {
                if let label, !label.isEmpty {
                    Text(label)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Brand.gradient).shadow(color: .black.opacity(0.3), radius: 4, y: 2))
                        .offset(y: 4)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear { withAnimation(.spring(duration: 0.45, bounce: 0.35)) { settled = true } }
    }
}
