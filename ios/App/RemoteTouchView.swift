import SwiftUI
import UIKit

/// Raw multi-touch turned into trackpad-style gestures. Used by the Mac screen and by the trackpad pad.
class RemoteTouchView: UIView {
    enum Gesture {
        case move(CGSize, speed: CGFloat)
        case tap(CGPoint, count: Int)
        case secondaryTap(CGPoint)
        case scroll(CGSize)
        case dragBegan(CGPoint)
        case dragMoved(CGSize, CGPoint, speed: CGFloat)
        case dragEnded(CGPoint)
        case pinch(scale: CGFloat, center: CGPoint)
        case pan(CGSize)
        /// Three fingers, like switching desktops on a Mac trackpad.
        case swipe(SwipeDirection)
    }

    enum SwipeDirection { case left, right, up, down }

    enum Style {
        /// Fingers move the pointer; hold still, then move to drag.
        case trackpad
        /// Fingers touch the Mac directly; moving drags, two fingers right-click.
        case direct
        /// Fingers only move and zoom the picture.
        case viewOnly
    }

    var style = Style.trackpad
    var onGesture: ((Gesture) -> Void)?

    private enum State { case idle, undecided, moving, dragging, spent, twoFingers, scrolling, pinching, panning, swiping }
    private var state = State.idle
    private var touches: [UITouch] = []
    private var last = CGPoint.zero
    private var start = CGPoint.zero
    private var startTime: TimeInterval = 0
    private var lastTime: TimeInterval = 0
    private var spread: CGFloat = 0
    private var startSpread: CGFloat = 0
    private var maxFingers = 0
    private var holdTimer: Timer?
    private var lastTap: (time: TimeInterval, point: CGPoint, count: Int)?
    private var scrollVelocity = CGSize.zero
    private var momentum: CADisplayLink?
    private let haptic = UIImpactFeedbackGenerator(style: .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { cancelGesture() }
    }

    func cancelGesture() {
        stopMomentum()
        holdTimer?.invalidate()
        if state == .dragging { onGesture?(.dragEnded(last)) }
        touches = []
        state = .idle
    }

    override func touchesBegan(_ new: Set<UITouch>, with event: UIEvent?) {
        stopMomentum()
        if touches.isEmpty { maxFingers = 0 }
        touches.append(contentsOf: new)
        maxFingers = max(maxFingers, touches.count)
        holdTimer?.invalidate()
        if state == .dragging { onGesture?(.dragEnded(last)) }
        last = centroid
        start = last
        lastTime = event?.timestamp ?? 0
        startTime = lastTime
        spread = currentSpread
        startSpread = spread
        scrollVelocity = .zero
        switch touches.count {
        case 1:
            state = style == .viewOnly ? .panning : .undecided
            // Touching directly, a slow tap is still a click; only the trackpad has hold to drag.
            guard style == .trackpad else { return }
            haptic.prepare()
            holdTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.held() }
            }
        case 2: state = .twoFingers
        default: state = style == .viewOnly ? .panning : .swiping
        }
    }

    private func held() {
        guard state == .undecided else { return }
        haptic.impactOccurred()
        state = .dragging
        onGesture?(.dragBegan(start))
    }

    override func touchesMoved(_ moved: Set<UITouch>, with event: UIEvent?) {
        guard !touches.isEmpty else { return }
        let point = centroid
        let delta = CGSize(width: point.x - last.x, height: point.y - last.y)
        let now = event?.timestamp ?? 0
        let elapsed = max(now - lastTime, 0.004)
        let speed = hypot(delta.width, delta.height) / elapsed
        let travel = hypot(point.x - start.x, point.y - start.y)

        switch state {
        case .undecided:
            // A quick tap often slides a few points. Wait a moment before calling it a move, so it still clicks.
            guard travel > (style == .direct || now - startTime < 0.12 ? 10 : 3) else { return }
            holdTimer?.invalidate()
            if style == .direct {
                state = .dragging
                onGesture?(.dragBegan(start))
                onGesture?(.dragMoved(delta, point, speed: speed))
            } else {
                state = .moving
                onGesture?(.move(delta, speed: speed))
            }
        case .moving:
            onGesture?(.move(delta, speed: speed))
        case .dragging:
            onGesture?(.dragMoved(delta, point, speed: speed))
        case .twoFingers:
            guard touches.count >= 2 else { return }
            if abs(currentSpread - startSpread) > 14 {
                state = .pinching
                spread = currentSpread
            } else if travel > 6 {
                state = style == .viewOnly ? .panning : .scrolling
            }
            return  // keep `last` so the first scroll step includes the travel so far
        case .scrolling:
            onGesture?(.scroll(delta))
            let blend: CGFloat = 0.35
            scrollVelocity.width += (delta.width / elapsed - scrollVelocity.width) * blend
            scrollVelocity.height += (delta.height / elapsed - scrollVelocity.height) * blend
        case .pinching:
            let current = currentSpread
            if spread > 0, touches.count >= 2 { onGesture?(.pinch(scale: current / spread, center: point)) }
            spread = current
            onGesture?(.pan(delta))
        case .panning:
            onGesture?(.pan(delta))
        case .swiping:
            guard travel > 40 else { break }
            state = .spent  // one step per swipe
            haptic.impactOccurred()
            let x = point.x - start.x, y = point.y - start.y
            onGesture?(.swipe(abs(x) > abs(y) ? (x < 0 ? .left : .right) : (y < 0 ? .up : .down)))
        case .idle, .spent:
            break
        }
        last = point
        lastTime = now
    }

    override func touchesEnded(_ ended: Set<UITouch>, with event: UIEvent?) { finish(ended, event: event, cancelled: false) }
    override func touchesCancelled(_ ended: Set<UITouch>, with event: UIEvent?) { finish(ended, event: event, cancelled: true) }

    private func finish(_ ended: Set<UITouch>, event: UIEvent?, cancelled: Bool) {
        let now = event?.timestamp ?? 0
        touches.removeAll { ended.contains($0) }
        holdTimer?.invalidate()
        guard touches.isEmpty else {
            // Lifting one of several fingers never turns into a pointer move or a click.
            last = centroid
            if state == .dragging { onGesture?(.dragEnded(last)) }
            if [.scrolling, .pinching, .panning, .swiping].contains(state) { state = .spent }
            return
        }
        let finished = state
        state = .idle
        if finished == .dragging { onGesture?(.dragEnded(last)) }
        guard !cancelled else { return }
        switch finished {
        case .undecided:
            var count = 1
            if let lastTap, now - lastTap.time < 0.35, hypot(lastTap.point.x - start.x, lastTap.point.y - start.y) < 30 {
                count = lastTap.count % 3 + 1
            }
            lastTap = (now, start, count)
            onGesture?(.tap(start, count: count))
        case .twoFingers where maxFingers == 2:
            onGesture?(.secondaryTap(start))
        case .scrolling:
            if now - lastTime < 0.06 { startMomentum() }
        case .spent where scrollVelocity != .zero:
            if now - lastTime < 0.06 { startMomentum() }
        default:
            break
        }
    }

    // MARK: Scroll momentum

    private func startMomentum() {
        guard hypot(scrollVelocity.width, scrollVelocity.height) > 120 else { return }
        momentum = CADisplayLink(target: self, selector: #selector(coast))
        momentum?.add(to: .main, forMode: .common)
    }

    private func stopMomentum() {
        momentum?.invalidate()
        momentum = nil
        scrollVelocity = .zero
    }

    @objc private func coast(_ display: CADisplayLink) {
        let step = display.targetTimestamp - display.timestamp
        onGesture?(.scroll(CGSize(width: scrollVelocity.width * step, height: scrollVelocity.height * step)))
        let decay = pow(0.04, step)
        scrollVelocity.width *= decay
        scrollVelocity.height *= decay
        if hypot(scrollVelocity.width, scrollVelocity.height) < 15 { stopMomentum() }
    }

    private var centroid: CGPoint {
        guard !touches.isEmpty else { return last }
        let points = touches.map { $0.location(in: self) }
        return CGPoint(x: points.map(\.x).reduce(0, +) / CGFloat(points.count),
                       y: points.map(\.y).reduce(0, +) / CGFloat(points.count))
    }

    private var currentSpread: CGFloat {
        guard touches.count >= 2 else { return 0 }
        let a = touches[0].location(in: self), b = touches[1].location(in: self)
        return hypot(a.x - b.x, a.y - b.y)
    }
}

/// The trackpad on the lower half of a folded iPhone Duo, or under the Mac's screen on other iPhones.
struct TrackpadSurface: UIViewRepresentable {
    let onGesture: (RemoteTouchView.Gesture) -> Void

    func makeUIView(context: Context) -> RemoteTouchView {
        let view = RemoteTouchView()
        view.isAccessibilityElement = true
        view.accessibilityLabel = "Trackpad"
        view.accessibilityTraits = .allowsDirectInteraction
        return view
    }

    func updateUIView(_ view: RemoteTouchView, context: Context) { view.onGesture = onGesture }
}
