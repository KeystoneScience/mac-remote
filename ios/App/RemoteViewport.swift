import AVFoundation
import SwiftUI
import UIKit

/// The Mac's picture, drawn to the very edges of its frame, with zoom, panning and pointer-following.
final class RemoteViewportView: RemoteTouchView {
    private let videoLayer: AVSampleBufferDisplayLayer
    private let stillLayer = CALayer()

    var videoSize = CGSize.zero { didSet { if videoSize != oldValue { reset() } } }
    /// Parts covered by the camera, rounded corners or the keyboard. A zoomed picture can be pulled clear of them.
    var clearInsets = UIEdgeInsets.zero { didSet { if clearInsets != oldValue { place(animated: true) } } }
    var onZoom: ((CGFloat) -> Void)?
    private(set) var zoom: CGFloat = 1
    private var origin = CGPoint.zero
    private var pointer = CGPoint(x: 0.5, y: 0.5)

    init(videoLayer: AVSampleBufferDisplayLayer) {
        self.videoLayer = videoLayer
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        videoLayer.videoGravity = .resize
        stillLayer.contentsGravity = .resize
        layer.addSublayer(stillLayer)
        layer.addSublayer(videoLayer)
        isAccessibilityElement = true
        accessibilityLabel = "Mac screen"
        accessibilityTraits = .allowsDirectInteraction
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOutSize else { return }
        laidOutSize = bounds.size
        reset()
    }

    func show(_ image: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stillLayer.contents = image
        videoLayer.isHidden = image != nil
        CATransaction.commit()
    }

    // MARK: Zoom

    private var fitted: CGSize {
        guard videoSize.width > 0, videoSize.height > 0 else { return bounds.size }
        let scale = min(bounds.width / videoSize.width, bounds.height / videoSize.height)
        return CGSize(width: videoSize.width * scale, height: videoSize.height * scale)
    }

    /// The zoom at which the picture covers the whole frame, with no bars.
    var fillZoom: CGFloat {
        let size = fitted
        guard size.width > 0, size.height > 0 else { return 1 }
        return max(bounds.width / size.width, bounds.height / size.height, 1)
    }

    /// Fill the frame whenever its shape changes (rotating, folding, unfolding).
    var fills = UserDefaults.standard.bool(forKey: "live.fill")
    private var laidOutSize = CGSize.zero

    /// Whole screen ↔ edge to edge. Where the picture already fills the frame, zooms in 2x instead.
    func toggleFill() {
        let zoomIn = zoom <= 1.01
        if fillZoom > 1.02 || !zoomIn {
            fills = zoomIn
            UserDefaults.standard.set(fills, forKey: "live.fill")
        }
        setZoom(zoomIn ? (fillZoom > 1.02 ? fillZoom : 2) : 1, around: CGPoint(x: bounds.midX, y: bounds.midY))
        if zoomIn { centerOnPointer() }
        place(animated: true)
    }

    private func reset() {
        // In a narrow frame (a phone held upright, or folded like a book) filling would hide most of the Mac.
        setZoom(fills && fillZoom < 1.6 ? fillZoom : 1, around: .zero)
        centerOnPointer()
        place(animated: false)
    }

    func pinch(_ scale: CGFloat, around center: CGPoint) {
        setZoom(min(max(zoom * scale, 1), 6), around: center)
        place(animated: false)
    }

    private func setZoom(_ value: CGFloat, around center: CGPoint) {
        let ratio = value / zoom
        origin = CGPoint(x: center.x - (center.x - origin.x) * ratio, y: center.y - (center.y - origin.y) * ratio)
        zoom = value
        onZoom?(value)
    }

    func pan(_ delta: CGSize) {
        origin.x += delta.width
        origin.y += delta.height
        place(animated: false)
    }

    // MARK: Pointer

    /// Keeps the Mac's pointer comfortably in view while zoomed in.
    func follow(_ point: CGPoint) {
        pointer = point
        guard overflows else { return }
        let size = contentSize
        let clear = bounds.inset(by: clearInsets)
        let area = clear.insetBy(dx: clear.width * 0.2, dy: clear.height * 0.2)
        let x = origin.x + point.x * size.width, y = origin.y + point.y * size.height
        if x < area.minX { origin.x += area.minX - x } else if x > area.maxX { origin.x += area.maxX - x }
        if y < area.minY { origin.y += area.minY - y } else if y > area.maxY { origin.y += area.maxY - y }
        place(animated: false)
    }

    private func centerOnPointer() {
        let size = contentSize
        origin = CGPoint(x: bounds.midX - pointer.x * size.width, y: bounds.midY - pointer.y * size.height)
    }

    private var overflows: Bool {
        let size = contentSize
        return size.width > bounds.width + 0.5 || size.height > bounds.height + 0.5 || clearInsets.bottom > 60
    }

    // MARK: Layout

    private var contentSize: CGSize {
        let size = fitted
        return CGSize(width: size.width * zoom, height: size.height * zoom)
    }

    private func place(animated: Bool) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let size = contentSize
        origin.x = clamp(origin.x, content: size.width, frame: bounds.width, before: clearInsets.left, after: clearInsets.right)
        origin.y = clamp(origin.y, content: size.height, frame: bounds.height, before: clearInsets.top, after: clearInsets.bottom)
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        let frame = CGRect(origin: origin, size: size)
        videoLayer.frame = frame
        stillLayer.frame = frame
        CATransaction.commit()
    }

    private func clamp(_ value: CGFloat, content: CGFloat, frame: CGFloat, before: CGFloat, after: CGFloat) -> CGFloat {
        // At rest the picture is centered on the whole display, camera area included.
        if content <= frame + 0.5 {
            let centered = (frame - content) / 2
            // Under a keyboard, let it slide up instead.
            return after > 60 ? min(max(value, min(centered, frame - after - content)), centered) : centered
        }
        return min(max(value, frame - content - after), before)
    }

    /// Where a touch lands on the Mac's screen, normalized.
    func macPoint(_ point: CGPoint) -> CGPoint {
        let size = contentSize
        guard size.width > 0, size.height > 0 else { return pointer }
        return CGPoint(x: min(max((point.x - origin.x) / size.width, 0), 1),
                       y: min(max((point.y - origin.y) / size.height, 0), 1))
    }
}

/// Lets SwiftUI buttons reach the viewport.
@MainActor
final class ViewportController: ObservableObject {
    weak var view: RemoteViewportView?
    @Published private(set) var isZoomed = false

    func toggleFill() { view?.toggleFill() }
    func zoomChanged(_ zoom: CGFloat) {
        let zoomed = zoom > 1.01
        if zoomed != isZoomed { isZoomed = zoomed }
    }
}

struct RemoteViewport: UIViewRepresentable {
    @ObservedObject var model: RemoteDesktopModel
    let controller: ViewportController
    let style: RemoteTouchView.Style
    let clearInsets: UIEdgeInsets
    let onTouch: () -> Void

    func makeUIView(context: Context) -> RemoteViewportView {
        let view = RemoteViewportView(videoLayer: model.videoLayer)
        controller.view = view
        view.onZoom = { [weak controller] zoom in
            DispatchQueue.main.async { controller?.zoomChanged(zoom) }
        }
        model.onPointer = { [weak view] in view?.follow($0) }
        model.onStill = { [weak view] in view?.show($0) }
        return view
    }

    func updateUIView(_ view: RemoteViewportView, context: Context) {
        if view.style != style {
            view.cancelGesture()
            view.style = style
        }
        view.videoSize = model.videoSize
        view.clearInsets = clearInsets
        if !model.isLegacy { view.show(nil) }
        view.onGesture = { [weak view, model, onTouch] gesture in
            guard let view else { return }
            onTouch()
            switch gesture {
            case .pinch(let scale, let center): view.pinch(scale, around: center)
            case .pan(let delta): view.pan(delta)
            default: model.handle(gesture, viewport: view)
            }
        }
    }
}

extension RemoteDesktopModel {
    /// `viewport` is nil for touches on the separate trackpad.
    func handle(_ gesture: RemoteTouchView.Gesture, viewport: RemoteViewportView?, zoom: CGFloat = 1) {
        let direct = viewport?.style == .direct ? viewport : nil
        let zoom = viewport?.zoom ?? zoom
        switch gesture {
        case .move(let delta, let speed):
            movePointer(by: delta, speed: speed, zoom: zoom)
        case .tap(let point, let count):
            click(at: direct?.macPoint(point), count: count)
        case .secondaryTap(let point):
            click(at: direct?.macPoint(point), button: "right")
        case .scroll(let delta):
            scroll(by: delta)
        case .dragBegan(let point):
            press(at: direct?.macPoint(point))
        case .dragMoved(let delta, let point, let speed):
            if let direct { drag(to: direct.macPoint(point)) } else { movePointer(by: delta, speed: speed, zoom: zoom) }
        case .dragEnded(let point):
            release(at: direct?.macPoint(point))
        case .swipe(let direction):
            swipe(direction)
        case .pinch, .pan:
            break
        }
    }
}
