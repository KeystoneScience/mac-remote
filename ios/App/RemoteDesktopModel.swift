import AVFoundation
import SwiftUI
import UIKit

enum MacModifier: String, CaseIterable, Identifiable {
    case shift, control, option, command

    var id: Self { self }
    var symbol: String {
        switch self {
        case .shift: "⇧"
        case .control: "⌃"
        case .option: "⌥"
        case .command: "⌘"
        }
    }
}

/// Owns the live connection and turns touches and keys into Mac input.
@MainActor
final class RemoteDesktopModel: ObservableObject {
    enum Phase: Equatable {
        case idle, connecting, live
        case failed(String)
        /// Another device took over; don't fight it by reconnecting.
        case replaced(String)
    }

    enum Latch { case once, locked }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var videoSize = CGSize.zero
    @Published private(set) var inputError: String?
    /// Modifiers waiting for the next key or click (`once`), or on until tapped again (`locked`).
    @Published private(set) var latched: [MacModifier: Latch] = [:]
    /// The Mac runs an agent without live sessions: JPEG video, touch input only.
    @Published private(set) var isLegacy = false

    /// The Mac's display is off, so there's no picture until it wakes.
    @Published private(set) var displayAsleep = false
    @Published private(set) var isWakingDisplay = false

    /// False with an agent from before sound.
    @Published private(set) var hasSound = false
    @Published var soundMode = UserDefaults.standard.string(forKey: "live.sound").flatMap(SoundMode.init) ?? .phone {
        didSet {
            UserDefaults.standard.set(soundMode.rawValue, forKey: "live.sound")
            link?.setSound(soundMode)
        }
    }

    /// Looking only: nothing reaches the Mac, whichever keys or gestures are used.
    var isViewOnly = false

    let videoLayer = AVSampleBufferDisplayLayer()
    var onPointer: ((CGPoint) -> Void)?
    var onStill: ((CGImage) -> Void)?

    private var link: RemoteLink?
    /// Set once Face ID passes. Without it nothing connects, not even Reconnect.
    private var isUnlocked = false
    private var generation = 0
    private var retryTask: Task<Void, Never>?
    private var legacyTask: Task<Void, Never>?
    private var legacyInput: Task<Void, Never>?
    private var errorTask: Task<Void, Never>?
    private var moveRemainder = CGSize.zero

    // MARK: Connection

    func start() {
        guard phase == .idle else { return }
        isUnlocked = true
        connect()
    }

    func stop() {
        isUnlocked = false
        disconnect()
        phase = .idle
    }

    func reconnect() {
        guard isUnlocked else { return }
        disconnect()
        connect()
    }

    func wakeDisplay() {
        guard !isWakingDisplay else { return }
        isWakingDisplay = true
        Task {
            let snapshot = await MacRemote.perform(.displayOn)
            // The Mac reports the display waking; this is for when it doesn't.
            if snapshot.error == nil, snapshot.actionError == nil { try? await Task.sleep(for: .seconds(5)) }
            guard isWakingDisplay else { return }
            isWakingDisplay = false
            if displayAsleep {
                showInputError(snapshot.error ?? snapshot.actionError ?? "The display didn't wake. Is the Mac's lid closed?")
            }
        }
    }

    private func disconnect() {
        generation += 1
        retryTask?.cancel()
        legacyTask?.cancel()
        legacyTask = nil
        legacyInput?.cancel()
        legacyInput = nil
        link?.stop()
        link = nil
        latched = [:]
    }

    private func connect(keepingError: Bool = false) {
        generation += 1
        let current = generation
        if !keepingError { phase = .connecting }
        isLegacy = false
        let request = MacRemote.makeRequest("remote/session?maxWidth=2560&sound=\(soundMode.rawValue)")
        link = RemoteLink(request: request, renderer: videoLayer.sampleBufferRenderer) { [weak self] event in
            Task { @MainActor in
                guard let self, self.generation == current else { return }
                self.handle(event)
            }
        }
        link?.start()
    }

    private func handle(_ event: RemoteLink.Event) {
        switch event {
        case .connected:
            break
        case .format(let size, let hasSound):
            if self.hasSound != hasSound { self.hasSound = hasSound }
            if videoSize != size { videoSize = size }
        case .firstFrame:
            phase = .live
        case .pointer(let point):
            onPointer?(point)
        case .displayAsleep(let asleep):
            if displayAsleep != asleep { displayAsleep = asleep }
            if !asleep { isWakingDisplay = false }
        case .notice("inputError", let message), .notice("soundError", let message):
            showInputError(message)
        case .notice("replaced", let message):
            disconnect()
            phase = .replaced(message)
        case .notice(_, let message):
            fail(message)
        case .refused(404, _):
            startLegacy()
        case .refused(_, let message):
            fail(message)
        case .closed(let message):
            fail(message ?? "The connection to the Mac was lost.")
        }
    }

    private func fail(_ message: String) {
        disconnect()
        // A drop while it was working is usually just the network moving: retry quickly before showing an error.
        let wasLive = phase == .live
        if !wasLive { displayAsleep = false }
        phase = wasLive ? .connecting : .failed(message)
        let current = generation
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wasLive ? 0.3 : 3))
            guard let self, !Task.isCancelled, self.generation == current else { return }
            self.connect(keepingError: true)
        }
    }

    private func showInputError(_ message: String) {
        inputError = message
        errorTask?.cancel()
        errorTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.inputError = nil
        }
    }

    // MARK: Older agents

    private func startLegacy() {
        link = nil
        isLegacy = true
        hasSound = false
        let current = generation
        legacyTask = Task { [weak self] in
            do {
                var reader = AsyncByteReader(try await MacRemote.stream().makeAsyncIterator())
                while !Task.isCancelled, let frame = try await reader.nextFrame() {
                    guard let image = await UIImage(data: frame)?.byPreparingForDisplay()?.cgImage else { continue }
                    guard let self, self.generation == current else { return }
                    self.videoSize = CGSize(width: image.width, height: image.height)
                    self.onStill?(image)
                    self.phase = .live
                }
                throw MacRemoteError.message("The connection to the Mac was lost.")
            } catch {
                guard let self, !Task.isCancelled, self.generation == current else { return }
                self.fail(MacRemote.describe(error))
            }
        }
    }

    private func send(_ payload: [String: Any]) {
        guard phase == .live, !isViewOnly else { return }
        guard isLegacy else {
            link?.send(payload)
            return
        }
        let previous = legacyInput
        legacyInput = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            do { try await MacRemote.sendInput(payload) } catch { self?.showInputError(MacRemote.describe(error)) }
        }
    }

    // MARK: Modifiers

    /// Tap for the next key or click, tap again to keep it on, tap a third time to turn it off.
    func tapModifier(_ modifier: MacModifier) {
        switch latched[modifier] {
        case nil: latched[modifier] = .once
        case .once: latched[modifier] = .locked
        case .locked: latched[modifier] = nil
        }
    }

    private func takeModifiers() -> [String] {
        let names = latched.keys.map(\.rawValue)
        if latched.values.contains(.once) { latched = latched.filter { $0.value == .locked } }
        return names
    }

    // MARK: Keyboard

    func key(_ code: UInt16, modifiers: [MacModifier] = []) {
        var names = Set(takeModifiers() + modifiers.map(\.rawValue))
        // Real arrow keys carry these flags, and macOS shortcuts such as ⌃→ only match with them.
        if (123...126).contains(code) { names.formUnion(["function", "numericPad"]) }
        send(["type": "keyPress", "keyCode": code, "modifiers": Array(names)])
    }

    /// The Mac's own shortcuts for the trackpad swipes. The desktop follows the fingers, so left goes to the next one.
    func swipe(_ direction: RemoteTouchView.SwipeDirection) {
        switch direction {
        case .left: key(124, modifiers: [.control])
        case .right: key(123, modifiers: [.control])
        case .up: key(126, modifiers: [.control])
        case .down: key(125, modifiers: [.control])
        }
    }

    /// Text from the iPhone keyboard. With ⌘, ⌃ or ⌥ latched, a single character is sent as a shortcut.
    func type(_ text: String) {
        if text == "\n" { return key(36) }
        if latched.keys.contains(where: { $0 != .shift }), text.count == 1, let code = MacKey.code(for: text) {
            return key(code)
        }
        let shift = latched[.shift] != nil
        _ = takeModifiers()
        send(["type": "text", "text": shift ? text.uppercased() : text])
    }

    // MARK: Pointer

    /// Trackpad movement in screen points. Slow moves are precise, quick ones cover more ground.
    func movePointer(by delta: CGSize, speed: CGFloat, zoom: CGFloat) {
        let gain = (1.1 + min(speed / 500, 2.4)) / max(sqrt(zoom), 1)
        send(["type": "moveRelative", "dx": Double(delta.width * gain), "dy": Double(delta.height * gain)])
    }

    /// `point` is normalized to the Mac's screen; nil means wherever the pointer is.
    func click(at point: CGPoint? = nil, button: String = "left", count: Int = 1) {
        pointerEvent("click", at: point, button: button, count: count)
    }

    func press(at point: CGPoint? = nil) { pointerEvent("down", at: point) }
    func release(at point: CGPoint? = nil) { pointerEvent("up", at: point) }
    func drag(to point: CGPoint) { send(["type": "move", "x": point.x, "y": point.y]) }

    private func pointerEvent(_ type: String, at point: CGPoint?, button: String = "left", count: Int = 1) {
        var type = type
        if isLegacy, type == "click", count == 2 { type = "doubleClick" }
        var payload: [String: Any] = ["type": type, "button": button, "clickCount": count]
        // Keep ⌘ and friends for the whole drag; use them up on the click or the release.
        payload["modifiers"] = type == "down" ? latched.keys.map(\.rawValue) : takeModifiers()
        if let point {
            payload["x"] = point.x
            payload["y"] = point.y
        }
        send(payload)
    }

    /// Content follows the fingers.
    func scroll(by delta: CGSize) {
        moveRemainder.width += delta.width * 2
        moveRemainder.height += delta.height * 2
        let dx = Int(moveRemainder.width), dy = Int(moveRemainder.height)
        guard dx != 0 || dy != 0 else { return }
        moveRemainder.width -= CGFloat(dx)
        moveRemainder.height -= CGFloat(dy)
        send(["type": "scroll", "dx": dx, "dy": dy])
    }
}
