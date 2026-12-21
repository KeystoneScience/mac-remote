import Foundation
import SwiftUI
import UIKit

@MainActor
final class RemoteDesktopModel: ObservableObject {
    @Published private(set) var image: UIImage?
    @Published private(set) var isConnecting = true
    @Published private(set) var error: String?
    @Published private(set) var inputError: String?
    @Published private(set) var frameCount = 0

    private var streamTask: Task<Void, Never>?
    private var streamGeneration = 0
    private var inputTail: Task<Void, Never>?
    private var inputErrorTask: Task<Void, Never>?
    private var moveTask: Task<Void, Never>?
    private var pendingMove: [String: Any]?
    private var pendingRelativeMove = (dx: 0.0, dy: 0.0)
    private var scrollTask: Task<Void, Never>?
    private var pendingScroll = (dx: 0, dy: 0)

    func start() {
        guard streamTask == nil else { return }
        streamGeneration += 1
        let generation = streamGeneration
        streamTask = Task { [weak self] in
            await self?.runStream(generation: generation)
        }
    }

    func stop() {
        streamGeneration += 1
        streamTask?.cancel()
        streamTask = nil
        inputTail?.cancel()
        inputTail = nil
        inputErrorTask?.cancel()
        inputErrorTask = nil
        moveTask?.cancel()
        moveTask = nil
        scrollTask?.cancel()
        scrollTask = nil
        pendingMove = nil
        pendingRelativeMove = (0, 0)
        pendingScroll = (0, 0)
    }

    func reconnect() {
        stop()
        image = nil
        error = nil
        isConnecting = true
        start()
    }

    func send(_ payload: [String: Any]) {
        switch payload["type"] as? String {
        case "move":
            pendingMove = payload
            if moveTask == nil {
                moveTask = Task { [weak self] in await self?.drainMoves() }
            }
        case "moveRelative":
            pendingRelativeMove.dx += (payload["dx"] as? NSNumber)?.doubleValue ?? 0
            pendingRelativeMove.dy += (payload["dy"] as? NSNumber)?.doubleValue ?? 0
            if moveTask == nil {
                moveTask = Task { [weak self] in await self?.drainMoves() }
            }
        case "scroll":
            pendingScroll.dx += (payload["dx"] as? NSNumber)?.intValue ?? 0
            pendingScroll.dy += (payload["dy"] as? NSNumber)?.intValue ?? 0
            if scrollTask == nil {
                scrollTask = Task { [weak self] in await self?.drainScroll() }
            }
        default:
            flushPendingInput()
            enqueueInput(payload)
        }
    }

    func sendKey(_ keyCode: UInt16) {
        sendKeySequence([keyCode])
    }

    func sendKeySequence(_ keyCodes: [UInt16]) {
        guard !keyCodes.isEmpty else { return }
        flushPendingInput()
        for keyCode in keyCodes {
            enqueueInput(["type": "keyDown", "keyCode": keyCode])
        }
        for keyCode in keyCodes.reversed() {
            enqueueInput(["type": "keyUp", "keyCode": keyCode])
        }
    }

    private func enqueueInput(_ payload: [String: Any]) {
        let previous = inputTail
        inputTail = Task { [weak self] in
            _ = await previous?.value
            guard !Task.isCancelled else { return }
            await self?.sendRequestAndReport(payload)
        }
    }

    private func sendRequestAndReport(_ payload: [String: Any]) async {
        do {
            try await MacRemote.sendInput(payload)
            inputError = nil
        } catch {
            guard !Task.isCancelled else { return }
            inputError = MacRemote.describe(error)
            inputErrorTask?.cancel()
            inputErrorTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                self?.inputError = nil
            }
        }
    }

    private func flushPendingInput() {
        moveTask?.cancel()
        moveTask = nil
        if let payload = pendingMove {
            pendingMove = nil
            enqueueInput(payload)
        }
        let relativeMove = pendingRelativeMove
        pendingRelativeMove = (0, 0)
        if relativeMove.dx != 0 || relativeMove.dy != 0 {
            enqueueInput(["type": "moveRelative", "dx": relativeMove.dx, "dy": relativeMove.dy])
        }
        scrollTask?.cancel()
        scrollTask = nil
        let delta = pendingScroll
        pendingScroll = (0, 0)
        if delta.dx != 0 || delta.dy != 0 {
            enqueueInput(["type": "scroll", "dx": delta.dx, "dy": delta.dy])
        }
    }

    private func drainMoves() async {
        defer { moveTask = nil }
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(8))
            guard !Task.isCancelled else { return }
            let payload: [String: Any]
            if let pendingMove {
                self.pendingMove = nil
                payload = pendingMove
            } else {
                let relativeMove = pendingRelativeMove
                pendingRelativeMove = (0, 0)
                guard relativeMove.dx != 0 || relativeMove.dy != 0 else { return }
                payload = ["type": "moveRelative", "dx": relativeMove.dx, "dy": relativeMove.dy]
            }
            await sendMoveRequestAndReport(payload)
            guard pendingMove != nil || pendingRelativeMove.dx != 0 || pendingRelativeMove.dy != 0 else { return }
        }
    }

    private func sendMoveRequestAndReport(_ payload: [String: Any]) async {
        do {
            try await MacRemote.sendInput(payload, timeout: 0.5)
        } catch {
            guard !Task.isCancelled else { return }
            inputError = MacRemote.describe(error)
        }
    }

    private func drainScroll() async {
        defer { scrollTask = nil }
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(25))
            guard !Task.isCancelled else { return }
            let delta = pendingScroll
            pendingScroll = (0, 0)
            guard delta.dx != 0 || delta.dy != 0 else { return }
            enqueueInput(["type": "scroll", "dx": delta.dx, "dy": delta.dy])
        }
    }

    private func runStream(generation: Int) async {
        while !Task.isCancelled {
            do {
                let bytes = try await MacRemote.stream()
                var reader = AsyncByteReader(bytes.makeAsyncIterator())
                guard generation == streamGeneration, !Task.isCancelled else { return }
                isConnecting = false
                error = nil
                while !Task.isCancelled, let frame = try await reader.nextFrame() {
                    let decoded: UIImage? = await Task.detached(priority: .userInitiated, operation: { () async -> UIImage? in
                        guard let image = UIImage(data: frame) else { return nil }
                        return await image.byPreparingForDisplay()
                    }).value
                    guard let decoded else { continue }
                    guard generation == streamGeneration, !Task.isCancelled else { return }
                    image = decoded
                    frameCount += 1
                }
            } catch is CancellationError {
                return
            } catch {
                guard generation == streamGeneration, !Task.isCancelled else { return }
                isConnecting = false
                self.error = error.localizedDescription
            }
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(800))
            guard generation == streamGeneration, !Task.isCancelled else { return }
            isConnecting = true
        }
    }
}

struct AsyncByteReader<Iterator: AsyncIteratorProtocol> where Iterator.Element == UInt8 {
    private var iterator: Iterator

    init(_ iterator: Iterator) {
        self.iterator = iterator
    }

    mutating private func nextByte() async throws -> UInt8? {
        try await iterator.next()
    }

    mutating private func readLine() async throws -> String? {
        var bytes = Data()
        while let byte = try await nextByte() {
            if byte == 10 {
                if bytes.last == 13 { bytes.removeLast() }
                return String(decoding: bytes, as: UTF8.self)
            }
            bytes.append(byte)
            if bytes.count > 4096 { return nil }
        }
        return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
    }

    mutating private func readData(count: Int) async throws -> Data? {
        guard count > 0, count < 8_000_000 else { return nil }
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            guard let byte = try await nextByte() else { return nil }
            data.append(byte)
        }
        return data
    }

    mutating func nextFrame() async throws -> Data? {
        while let line = try await readLine() {
            guard line == "--frame" else { continue }
            var length: Int?
            while let header = try await readLine(), !header.isEmpty {
                let parts = header.split(separator: ":", maxSplits: 1).map(String.init)
                if parts.count == 2, parts[0].lowercased() == "content-length" {
                    length = Int(parts[1].trimmingCharacters(in: .whitespaces))
                }
            }
            guard let length, let frame = try await readData(count: length) else { return nil }
            _ = try await readLine()
            return frame
        }
        return nil
    }
}

struct RemoteDesktopView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @StateObject private var model = RemoteDesktopModel()
    @State private var keyboardText = ""
    @State private var keyboardFocused = false
    @State private var pointerPosition = CGPoint(x: 0.5, y: 0.5)
    @State private var pointerButtonDown = false
    @State private var clipboardStatus: String?
    @State private var suppressKeyboardReset = false
    @State private var isAuthorized = false
    @State private var authorizationError: String?
    @State private var modeGate = TinyComputerModeGate()
    @State private var tinyComputerMode = false
    @State private var tinyInputMode: TinyInputMode = .trackpad
    @State private var dragLock = false
    @State private var viewOnlyMode = false
    @State private var viewOnlyScale: CGFloat = 1
    @State private var viewOnlyOffset = CGSize.zero
    @GestureState private var viewOnlyGestureScale: CGFloat = 1
    @GestureState private var viewOnlyGestureOffset = CGSize.zero
    @FocusState private var textFieldFocused: Bool

    private let passkeyPassthroughCallSite = "MacRemote.passkeyPassthrough()"

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                if tinyComputerMode && !viewOnlyMode {
                    tinyComputerLayout(in: geometry.size)
                } else {
                    fullScreenLayout
                }
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Mac Remote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.black, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 10) {
                        Button {
                            model.reconnect()
                        } label: {
                            Image(systemName: model.isConnecting ? "arrow.triangle.2.circlepath" : "wifi")
                        }
                        .disabled(model.isConnecting)
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                tinyComputerMode.toggle()
                            }
                        } label: {
                            Label(tinyComputerMode ? "Screen" : "Tiny", systemImage: tinyComputerMode ? "rectangle.inset.filled" : "rectangle.split.2x1")
                        }
                        Button {
                            releasePointerButtonIfNeeded()
                            withAnimation(.easeInOut(duration: 0.2)) {
                                viewOnlyMode.toggle()
                            }
                        } label: {
                            Label(viewOnlyMode ? "Control" : "View only",
                                  systemImage: viewOnlyMode ? "hand.point.up.left.fill" : "eye.fill")
                        }
                    }
                }
            }
            .task { await authorizeAndStart() }
            .onDisappear {
                releasePointerButtonIfNeeded()
                model.stop()
                modeGate.leave()
                isAuthorized = false
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task { await authorizeAndStart() }
                } else {
                    releasePointerButtonIfNeeded()
                    model.stop()
                    modeGate.leave()
                    isAuthorized = false
                }
            }
            .overlay(alignment: .top) { keyboardField }
        }
    }

    private func authorizeAndStart() async {
        guard scenePhase == .active, !isAuthorized else { return }
        do {
            try await modeGate.requireUnlock()
            isAuthorized = true
            authorizationError = nil
            model.start()
        } catch {
            isAuthorized = false
            authorizationError = error.localizedDescription
        }
    }

    private var fullScreenLayout: some View {
        ZStack(alignment: .top) {
            desktopSurface
                .ignoresSafeArea(.keyboard)
            HStack {
                Label("Mac screen", systemImage: "laptopcomputer")
                    .font(.caption.weight(.semibold))
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        tinyComputerMode = true
                    }
                } label: {
                    Label("Tiny Computer", systemImage: "rectangle.split.2x1")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.black.opacity(0.58))
        }
    }

    private func tinyComputerLayout(in size: CGSize) -> some View {
        let imageRatio = model.image.map { $0.size.height / max($0.size.width, 1) } ?? 0.625
        let imageHeight = size.width * imageRatio
        let screenHeight = min(max(220, imageHeight), size.height * 0.58)
        return VStack(spacing: 0) {
            tinyComputerScreen
                .frame(maxWidth: .infinity)
                .frame(height: screenHeight)
            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(height: 1)
            tinyComputerInputPanel
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(red: 0.075, green: 0.08, blue: 0.095))
        }
        .background(Color.black)
    }

    private var tinyComputerScreen: some View {
        desktopSurface
            .ignoresSafeArea(.keyboard)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var tinyComputerInputPanel: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Tiny computer")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text(model.isConnecting ? "Connecting…" : "Mac screen live")
                            .font(.caption)
                            .foregroundStyle(model.isConnecting ? .orange : .green)
                    }
                    Spacer()
                    Button {
                        toggleKeyboardInput()
                    } label: {
                        Image(systemName: keyboardFocused ? "keyboard.fill" : "keyboard")
                            .font(.headline)
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(.bordered)
                    .tint(keyboardFocused ? .cyan : .white)
                    .accessibilityLabel("Use iPhone keyboard")
                }

                Picker("Input mode", selection: $tinyInputMode) {
                    ForEach(TinyInputMode.allCases) { mode in
                        Label(mode.title, systemImage: mode.symbol)
                            .tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .tint(.cyan)
                .accessibilityLabel("Tiny computer input mode")

                switch tinyInputMode {
                case .pointer:
                    tinyPointerSurface
                case .trackpad:
                    tinyTrackpadSurface
                case .typing:
                    tinyTypingSurface
                }

                tinyPowerActions

                Text("Wake display works while the Mac is awake. Unlocking still requires Touch ID, password, or Apple Watch on the Mac.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)

                HStack(spacing: 8) {
                    clipboardButton(symbol: "arrow.down.doc", title: "Get clipboard") {
                        pullClipboardFromMac()
                    }
                    clipboardButton(symbol: "arrow.up.doc", title: "Send clipboard") {
                        pushClipboardToMac()
                    }
                }

                if let clipboardStatus {
                    Text(clipboardStatus)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                HStack(spacing: 6) {
                    Image(systemName: "touchid")
                    Text("Passkey handoff")
                    Text("needs parent API")
                        .foregroundStyle(.orange)
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Passkey handoff needs \(passkeyPassthroughCallSite)")
            }
            .padding(12)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var tinyPointerSurface: some View {
        ZStack {
            if let image = model.image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(0.72)
            } else {
                Color.white.opacity(0.06)
            }
            RemoteTouchSurface(
                onTap: { point in sendPoint(type: "click", point: point) },
                onDragStart: { point in
                    if dragLock { sendPoint(type: "down", point: point) }
                },
                onMove: { point in
                    if dragLock { sendPoint(type: "move", point: point) }
                },
                onDragEnd: { point in
                    if dragLock { sendPoint(type: "up", point: point) }
                },
                onScroll: { delta in
                    model.send(["type": "scroll", "dx": Int(delta.width * 2.4), "dy": Int(-delta.height * 2.4)])
                })
            VStack(spacing: 4) {
                Image(systemName: "cursorarrow.click.2")
                    .font(.title3)
                Text("Pointer")
                    .font(.caption.weight(.semibold))
                Text(dragLock ? "Tap, drag, or two-finger scroll" : "Tap to click · enable drag below")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.white.opacity(0.72))
            .allowsHitTesting(false)
        }
        .frame(minHeight: 105, maxHeight: 150)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(alignment: .bottom) {
            dragToggle
                .padding(8)
        }
    }

    private var tinyTrackpadSurface: some View {
        VStack(spacing: 8) {
            RelativeTrackpadSurface(
                onTap: { sendPointerClick() },
                onSecondaryTap: { sendPointerClick(button: "right") },
                onDragStart: { if dragLock { sendPointerButton(type: "down") } },
                onMove: { delta in movePointer(by: delta, sensitivity: 1.65) },
                onDragEnd: { if dragLock { sendPointerButton(type: "up") } },
                onScroll: { delta in
                    model.send(["type": "scroll", "dx": Int(delta.width * 2.4), "dy": Int(-delta.height * 2.4)])
                })
                .frame(minHeight: 105, maxHeight: 150)
                .background(
                    LinearGradient(
                        colors: [Color.white.opacity(0.12), Color.white.opacity(0.055)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    VStack(spacing: 5) {
                        Image(systemName: "rectangle.and.hand.point.up.left.fill")
                            .font(.title3)
                        Text("Trackpad")
                            .font(.caption.weight(.semibold))
                        Text("Move only · two fingers scroll")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .foregroundStyle(.white.opacity(0.45))
                    .allowsHitTesting(false)
                }

            dragToggle
        }
    }

    private var dragToggle: some View {
        HStack(spacing: 8) {
            Label(dragLock ? "Drag enabled" : "Move only", systemImage: dragLock ? "hand.draw.fill" : "cursorarrow.motionlines")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
            Spacer()
            Button(dragLock ? "Disable drag" : "Enable drag") {
                releasePointerButtonIfNeeded()
                dragLock.toggle()
            }
            .font(.caption2.weight(.semibold))
            .buttonStyle(.bordered)
            .tint(dragLock ? .orange : .white)
        }
    }

    private var tinyTypingSurface: some View {
        VStack(spacing: 8) {
            tinyKeyboard
            tinyComputerActions
        }
    }

    private var tinyPowerActions: some View {
        HStack(spacing: 8) {
            tinyActionButton("Wake display", "sun.max.fill") {
                performTinyAction(.displayOn, success: "Display wake requested")
            }
            tinyActionButton("Lock Mac", "lock.fill") {
                performTinyAction(.lock, success: "Mac locked")
            }
        }
    }

    private var tinyKeyboard: some View {
        VStack(spacing: 5) {
            ForEach(Array(TinyComputerKeyboard.rows.enumerated()), id: \.offset) { _, row in
                weightedKeyRow(row)
            }
            weightedKeyRow([
                TinyKey(label: "⌘", keyCode: 55, width: 1.1),
                TinyKey(label: "⌥", keyCode: 58, width: 1.1),
                TinyKey(label: "space", keyCode: 49, width: 4.6),
                TinyKey(label: "←", keyCode: 123, width: 1.1),
                TinyKey(label: "↓", keyCode: 125, width: 1.1),
                TinyKey(label: "↑", keyCode: 126, width: 1.1),
                TinyKey(label: "→", keyCode: 124, width: 1.1)
            ])
        }
    }

    private var tinyComputerActions: some View {
        HStack(spacing: 6) {
            tinyActionButton("⌘C", "doc.on.doc") { sendShortcut([55, 8]) }
            tinyActionButton("⌘V", "doc.on.clipboard") { sendShortcut([55, 9]) }
            tinyActionButton("⌘W", "xmark.square") { sendShortcut([55, 13]) }
            tinyActionButton("⌘Space", "magnifyingglass") { sendShortcut([55, 49]) }
        }
    }

    private var desktopSurface: some View {
        if viewOnlyMode {
            return AnyView(viewOnlySurface)
        }
        return AnyView(interactiveDesktopSurface)
    }

    private var interactiveDesktopSurface: some View {
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                Color.black
                if let image = model.image {
                    let size = fittedSize(image.size, in: geometry.size)
                    ZStack(alignment: .top) {
                        Image(uiImage: image)
                            .resizable()
                            .interpolation(.medium)
                            .scaledToFit()
                            .frame(width: size.width, height: size.height)
                        RemoteTouchSurface(
                            onTap: { point in sendPoint(type: "click", point: point) },
                            onDragStart: { point in sendPoint(type: "down", point: point) },
                            onMove: { point in sendPoint(type: "move", point: point) },
                            onDragEnd: { point in sendPoint(type: "up", point: point) },
                            onScroll: { delta in
                                model.send(["type": "scroll", "dx": Int(delta.width * 2.4), "dy": Int(-delta.height * 2.4)])
                            })
                            .frame(width: size.width, height: size.height)
                    }
                } else if model.isConnecting {
                    ProgressView("Connecting to Mac…")
                        .tint(.white)
                        .foregroundStyle(.white)
                }
                if let authorizationError {
                    VStack(spacing: 10) {
                        Image(systemName: "faceid")
                            .font(.title)
                        Text("Tiny Computer mode is locked")
                            .font(.headline)
                        Text(authorizationError)
                            .multilineTextAlignment(.center)
                            .font(.footnote)
                        Button("Unlock") { Task { await authorizeAndStart() } }
                            .buttonStyle(.borderedProminent)
                    }
                    .foregroundStyle(.white)
                    .padding(18)
                    .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 16))
                    .padding()
                } else if let error = model.error {
                    VStack(spacing: 10) {
                        Image(systemName: "wifi.exclamationmark")
                            .font(.title)
                        Text(error)
                            .multilineTextAlignment(.center)
                            .font(.footnote)
                        Button("Reconnect") { model.reconnect() }
                            .buttonStyle(.borderedProminent)
                    }
                    .foregroundStyle(.white)
                    .padding(18)
                    .background(.black.opacity(0.74), in: RoundedRectangle(cornerRadius: 16))
                    .padding()
                } else if let inputError = model.inputError {
                    Text(inputError)
                        .font(.caption)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.red.opacity(0.82), in: Capsule())
                        .padding()
                }
            }
        }
        .frame(minHeight: 220)
    }

    private var viewOnlySurface: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black
                if let image = model.image {
                    let size = fittedSize(image.size, in: geometry.size)
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.medium)
                        .scaledToFit()
                        .frame(width: size.width, height: size.height)
                        .scaleEffect(viewOnlyScale * viewOnlyGestureScale)
                        .offset(
                            x: viewOnlyOffset.width + viewOnlyGestureOffset.width,
                            y: viewOnlyOffset.height + viewOnlyGestureOffset.height)
                        .simultaneousGesture(
                            MagnificationGesture()
                                .updating($viewOnlyGestureScale) { value, state, _ in
                                    state = value
                                }
                                .onEnded { value in
                                    viewOnlyScale = min(max(viewOnlyScale * value, 1), 4)
                                }
                        )
                        .simultaneousGesture(
                            DragGesture()
                                .updating($viewOnlyGestureOffset) { value, state, _ in
                                    state = value.translation
                                }
                                .onEnded { value in
                                    viewOnlyOffset.width += value.translation.width
                                    viewOnlyOffset.height += value.translation.height
                                }
                        )
                } else if model.isConnecting {
                    ProgressView("Connecting to Mac…")
                        .tint(.white)
                        .foregroundStyle(.white)
                }
                VStack {
                    HStack {
                        Label("View only", systemImage: "eye.fill")
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Button("Reset zoom") {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                viewOnlyScale = 1
                                viewOnlyOffset = .zero
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                    }
                    .foregroundStyle(.white)
                    .padding(10)
                    .background(.black.opacity(0.58))
                    Spacer()
                }
            }
            .clipped()
        }
        .frame(minHeight: 220)
    }

    private var compactControls: some View {
        HStack(spacing: 10) {
            controlButton("keyboard", "Type", focused: keyboardFocused) {
                toggleKeyboardInput()
            }
            controlButton("cursorarrow", "Pointer", focused: true) { pointerPosition = CGPoint(x: 0.5, y: 0.5) }
            Text("\(model.frameCount) frames")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 48)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    private var keyboardField: some View {
        TextField("", text: $keyboardText)
            .focused($textFieldFocused)
            .textFieldStyle(.plain)
            .frame(width: 1, height: 1)
            .opacity(0.01)
            .allowsHitTesting(false)
            .onChange(of: textFieldFocused) { _, focused in
                keyboardFocused = focused
            }
            .onChange(of: keyboardText) { oldValue, newValue in
                guard newValue != oldValue else { return }
                if suppressKeyboardReset {
                    suppressKeyboardReset = false
                    return
                }
                if newValue.count > oldValue.count {
                    let prefix = newValue.hasPrefix(oldValue) ? String(newValue.dropFirst(oldValue.count)) : newValue
                    if !prefix.isEmpty { model.send(["type": "text", "text": prefix]) }
                } else if newValue.count < oldValue.count {
                    model.sendKey(51)
                }
                suppressKeyboardReset = true
                keyboardText = ""
            }
    }

    private func tinyKeyButton(_ key: TinyKey) -> some View {
        Button {
            model.sendKey(key.keyCode)
        } label: {
            Text(key.label)
                .font(.system(size: key.label.count > 3 ? 9 : 13, weight: .medium, design: .rounded))
                .minimumScaleFactor(0.7)
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 27)
        }
        .buttonStyle(TinyKeyButtonStyle())
        .accessibilityLabel(key.label)
    }

    private func weightedKeyRow(_ keys: [TinyKey]) -> some View {
        GeometryReader { geometry in
            let spacing = CGFloat(max(keys.count - 1, 0) * 4)
            let availableWidth = max(geometry.size.width - spacing, 1)
            let totalWeight = max(keys.map(\.width).reduce(0, +), 1)
            HStack(spacing: 4) {
                ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                    tinyKeyButton(key)
                        .frame(width: max(20, availableWidth * key.width / totalWeight))
                }
            }
        }
        .frame(height: 28)
    }

    private func tinyActionButton(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.caption2.weight(.semibold))
                .labelStyle(.titleAndIcon)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, minHeight: 28)
        }
        .buttonStyle(.bordered)
        .tint(.white.opacity(0.7))
    }

    private func clipboardButton(symbol: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.caption2.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 28)
        }
        .buttonStyle(.bordered)
        .tint(.cyan)
    }

    private func controlButton(_ symbol: String, _ title: String, focused: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .frame(maxWidth: .infinity, minHeight: 40)
        }
        .buttonStyle(.borderedProminent)
        .tint(focused ? .blue : .gray)
    }

    private func toggleKeyboardInput() {
        keyboardFocused.toggle()
        textFieldFocused = keyboardFocused
    }

    private func sendShortcut(_ keyCodes: [UInt16]) {
        model.sendKeySequence(keyCodes)
    }

    private func sendPointerClick(button: String = "left") {
        model.send(["type": "click", "button": button, "x": pointerPosition.x, "y": pointerPosition.y])
    }

    private func sendPointerButton(type: String) {
        pointerButtonDown = type == "down"
        model.send(["type": type, "x": pointerPosition.x, "y": pointerPosition.y])
    }

    private func movePointer(by delta: CGSize, sensitivity: CGFloat) {
        let pixelsPerPoint: CGFloat = 10 * sensitivity
        model.send([
            "type": "moveRelative",
            "dx": Double(delta.width * pixelsPerPoint),
            "dy": Double(delta.height * pixelsPerPoint)
        ])
    }

    private func sendPoint(type: String, point: CGPoint) {
        model.send(["type": type, "x": point.x, "y": point.y])
    }

    private func pullClipboardFromMac() {
        Task {
            do {
                let text = try await MacRemote.clipboard()
                MacRemote.setLocalClipboard(text)
                clipboardStatus = text.isEmpty ? "Mac clipboard is empty" : "Copied Mac clipboard to iPhone"
            } catch {
                clipboardStatus = "Clipboard read failed"
            }
        }
    }

    private func pushClipboardToMac() {
        let text = UIPasteboard.general.string ?? ""
        guard !text.isEmpty else {
            clipboardStatus = "iPhone clipboard is empty"
            return
        }
        Task {
            do {
                try await MacRemote.setClipboard(text)
                clipboardStatus = "Sent iPhone clipboard to Mac"
            } catch {
                clipboardStatus = "Clipboard send failed"
            }
        }
    }

    private func releasePointerButtonIfNeeded() {
        guard pointerButtonDown else { return }
        pointerButtonDown = false
        model.send(["type": "up", "x": pointerPosition.x, "y": pointerPosition.y])
    }

    private func performTinyAction(_ action: MacAction, success: String) {
        Task {
            let snapshot = await MacRemote.perform(action)
            if let error = snapshot.error ?? snapshot.actionError {
                clipboardStatus = error
            } else {
                clipboardStatus = success
            }
        }
    }

    private func fittedSize(_ imageSize: CGSize, in container: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0 else { return container }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }
}

private enum TinyInputMode: String, CaseIterable, Identifiable {
    case pointer
    case trackpad
    case typing

    var id: Self { self }

    var title: String {
        switch self {
        case .pointer: return "Pointer"
        case .trackpad: return "Trackpad"
        case .typing: return "Typing"
        }
    }

    var symbol: String {
        switch self {
        case .pointer: return "cursorarrow.click.2"
        case .trackpad: return "rectangle.and.hand.point.up.left.fill"
        case .typing: return "keyboard"
        }
    }
}

private struct TinyKey: Hashable {
    let label: String
    let keyCode: UInt16
    let width: CGFloat
}

private enum TinyComputerKeyboard {
    static let rows: [[TinyKey]] = [
        [TinyKey(label: "esc", keyCode: 53, width: 1.2), TinyKey(label: "1", keyCode: 18, width: 1), TinyKey(label: "2", keyCode: 19, width: 1), TinyKey(label: "3", keyCode: 20, width: 1), TinyKey(label: "4", keyCode: 21, width: 1), TinyKey(label: "5", keyCode: 23, width: 1), TinyKey(label: "6", keyCode: 22, width: 1), TinyKey(label: "7", keyCode: 26, width: 1), TinyKey(label: "8", keyCode: 28, width: 1), TinyKey(label: "9", keyCode: 25, width: 1), TinyKey(label: "0", keyCode: 29, width: 1), TinyKey(label: "⌫", keyCode: 51, width: 1.2)],
        [TinyKey(label: "tab", keyCode: 48, width: 1.35), TinyKey(label: "Q", keyCode: 12, width: 1), TinyKey(label: "W", keyCode: 13, width: 1), TinyKey(label: "E", keyCode: 14, width: 1), TinyKey(label: "R", keyCode: 15, width: 1), TinyKey(label: "T", keyCode: 17, width: 1), TinyKey(label: "Y", keyCode: 16, width: 1), TinyKey(label: "U", keyCode: 32, width: 1), TinyKey(label: "I", keyCode: 34, width: 1), TinyKey(label: "O", keyCode: 31, width: 1), TinyKey(label: "P", keyCode: 35, width: 1), TinyKey(label: "↩", keyCode: 36, width: 1.35)],
        [TinyKey(label: "caps", keyCode: 57, width: 1.55), TinyKey(label: "A", keyCode: 0, width: 1), TinyKey(label: "S", keyCode: 1, width: 1), TinyKey(label: "D", keyCode: 2, width: 1), TinyKey(label: "F", keyCode: 3, width: 1), TinyKey(label: "G", keyCode: 5, width: 1), TinyKey(label: "H", keyCode: 4, width: 1), TinyKey(label: "J", keyCode: 38, width: 1), TinyKey(label: "K", keyCode: 40, width: 1), TinyKey(label: "L", keyCode: 37, width: 1), TinyKey(label: ";", keyCode: 41, width: 1), TinyKey(label: "'", keyCode: 39, width: 1)],
        [TinyKey(label: "shift", keyCode: 56, width: 1.65), TinyKey(label: "Z", keyCode: 6, width: 1), TinyKey(label: "X", keyCode: 7, width: 1), TinyKey(label: "C", keyCode: 8, width: 1), TinyKey(label: "V", keyCode: 9, width: 1), TinyKey(label: "B", keyCode: 11, width: 1), TinyKey(label: "N", keyCode: 45, width: 1), TinyKey(label: "M", keyCode: 46, width: 1), TinyKey(label: ",", keyCode: 43, width: 1), TinyKey(label: ".", keyCode: 47, width: 1), TinyKey(label: "/", keyCode: 44, width: 1), TinyKey(label: "shift", keyCode: 56, width: 1.65)]
    ]
}

private struct TinyKeyButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white.opacity(configuration.isPressed ? 0.55 : 0.9))
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(configuration.isPressed ? Color.cyan.opacity(0.5) : Color.white.opacity(0.1)))
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .stroke(Color.white.opacity(0.07), lineWidth: 0.5)
            }
    }
}

struct RemoteTouchSurface: UIViewRepresentable {
    let onTap: (CGPoint) -> Void
    let onDragStart: (CGPoint) -> Void
    let onMove: (CGPoint) -> Void
    let onDragEnd: (CGPoint) -> Void
    let onScroll: (CGSize) -> Void

    func makeUIView(context: Context) -> TouchSurfaceView {
        let view = TouchSurfaceView()
        view.callbacks = .init(onTap: onTap, onDragStart: onDragStart, onMove: onMove, onDragEnd: onDragEnd, onScroll: onScroll)
        return view
    }

    func updateUIView(_ uiView: TouchSurfaceView, context: Context) {
        uiView.callbacks = .init(onTap: onTap, onDragStart: onDragStart, onMove: onMove, onDragEnd: onDragEnd, onScroll: onScroll)
    }
}

final class TouchSurfaceView: UIView {
    struct Callbacks {
        let onTap: (CGPoint) -> Void
        let onDragStart: (CGPoint) -> Void
        let onMove: (CGPoint) -> Void
        let onDragEnd: (CGPoint) -> Void
        let onScroll: (CGSize) -> Void
    }

    var callbacks: Callbacks?
    private var activeTouches: [ObjectIdentifier: UITouch] = [:]
    private var lastCentroid = CGPoint.zero
    private var startPoint = CGPoint.zero
    private var lastPoint = CGPoint.zero
    private var dragging = false
    private var scrolling = false
    private var usedMultipleTouches = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let wasEmpty = activeTouches.isEmpty
        for touch in touches { activeTouches[ObjectIdentifier(touch)] = touch }
        let centroid = centroidOfTouches()
        if activeTouches.count == 1 && wasEmpty {
            startPoint = centroid
            lastPoint = centroid
            dragging = false
            scrolling = false
            usedMultipleTouches = false
        } else if activeTouches.count >= 2 {
            usedMultipleTouches = true
            scrolling = true
            if dragging { callbacks?.onDragEnd(normalized(lastPoint)) }
            dragging = false
            lastCentroid = centroid
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { activeTouches[ObjectIdentifier(touch)] = touch }
        let centroid = centroidOfTouches()
        if scrolling {
            guard activeTouches.count >= 2 else { return }
            let delta = CGSize(width: centroid.x - lastCentroid.x, height: centroid.y - lastCentroid.y)
            if abs(delta.width) > 0.5 || abs(delta.height) > 0.5 { callbacks?.onScroll(delta) }
            lastCentroid = centroid
            return
        }
        guard activeTouches.count == 1, !usedMultipleTouches else { return }
        let distance = hypot(centroid.x - startPoint.x, centroid.y - startPoint.y)
        if !dragging, distance > 8 {
            dragging = true
            callbacks?.onDragStart(normalized(startPoint))
        }
        if dragging { callbacks?.onMove(normalized(centroid)) }
        lastPoint = centroid
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { activeTouches.removeValue(forKey: ObjectIdentifier(touch)) }
        let point = lastPoint
        if activeTouches.isEmpty {
            if dragging { callbacks?.onDragEnd(normalized(point)) }
            else if !usedMultipleTouches { callbacks?.onTap(normalized(point)) }
            dragging = false
            scrolling = false
            usedMultipleTouches = false
        } else if scrolling {
            lastCentroid = centroidOfTouches()
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { activeTouches.removeValue(forKey: ObjectIdentifier(touch)) }
        if dragging { callbacks?.onDragEnd(normalized(lastPoint)) }
        dragging = false
        scrolling = false
        usedMultipleTouches = false
    }

    private func centroidOfTouches() -> CGPoint {
        guard !activeTouches.isEmpty else { return lastPoint }
        let points = activeTouches.values.map { $0.location(in: self) }
        return CGPoint(x: points.map(\.x).reduce(0, +) / CGFloat(points.count), y: points.map(\.y).reduce(0, +) / CGFloat(points.count))
    }

    private func normalized(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: min(max(point.x / max(bounds.width, 1), 0), 1),
            y: min(max(point.y / max(bounds.height, 1), 0), 1))
    }
}

struct RelativeTrackpadSurface: UIViewRepresentable {
    let onTap: () -> Void
    let onSecondaryTap: () -> Void
    let onDragStart: () -> Void
    let onMove: (CGSize) -> Void
    let onDragEnd: () -> Void
    let onScroll: (CGSize) -> Void

    func makeUIView(context: Context) -> RelativeTrackpadView {
        let view = RelativeTrackpadView()
        view.callbacks = .init(onTap: onTap, onSecondaryTap: onSecondaryTap, onDragStart: onDragStart, onMove: onMove, onDragEnd: onDragEnd, onScroll: onScroll)
        return view
    }

    func updateUIView(_ uiView: RelativeTrackpadView, context: Context) {
        uiView.callbacks = .init(onTap: onTap, onSecondaryTap: onSecondaryTap, onDragStart: onDragStart, onMove: onMove, onDragEnd: onDragEnd, onScroll: onScroll)
    }
}

final class RelativeTrackpadView: UIView {
    private enum GestureState {
        case idle
        case single
        case dragging
        case scrolling
    }

    struct Callbacks {
        let onTap: () -> Void
        let onSecondaryTap: () -> Void
        let onDragStart: () -> Void
        let onMove: (CGSize) -> Void
        let onDragEnd: () -> Void
        let onScroll: (CGSize) -> Void
    }

    var callbacks: Callbacks?
    private var activeTouches: [ObjectIdentifier: UITouch] = [:]
    private var lastPoint = CGPoint.zero
    private var lastCentroid = CGPoint.zero
    private var travel = CGFloat.zero
    private var state = GestureState.idle

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let wasEmpty = activeTouches.isEmpty
        for touch in touches { activeTouches[ObjectIdentifier(touch)] = touch }
        let centroid = centroidOfTouches()
        if activeTouches.count == 1 && wasEmpty {
            lastPoint = centroid
            travel = 0
            state = .single
        } else if activeTouches.count >= 2 {
            if state == .dragging { callbacks?.onDragEnd() }
            state = .scrolling
            lastCentroid = centroid
            travel = 0
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { activeTouches[ObjectIdentifier(touch)] = touch }
        let centroid = centroidOfTouches()
        if state == .scrolling {
            guard activeTouches.count >= 2 else { return }
            let delta = CGSize(width: centroid.x - lastCentroid.x, height: centroid.y - lastCentroid.y)
            travel += hypot(delta.width, delta.height)
            if abs(delta.width) > 0.5 || abs(delta.height) > 0.5 { callbacks?.onScroll(delta) }
            lastCentroid = centroid
            return
        }

        let delta = CGSize(width: centroid.x - lastPoint.x, height: centroid.y - lastPoint.y)
        travel += hypot(delta.width, delta.height)
        guard (state == .single || state == .dragging), activeTouches.count == 1 else { return }
        if state == .single, travel > 8 {
            state = .dragging
            callbacks?.onDragStart()
        }
        if abs(delta.width) > 0.1 || abs(delta.height) > 0.1 {
            callbacks?.onMove(delta)
        }
        lastPoint = centroid
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { activeTouches.removeValue(forKey: ObjectIdentifier(touch)) }
        guard activeTouches.isEmpty else {
            if state == .scrolling { lastCentroid = centroidOfTouches() }
            return
        }
        switch state {
        case .dragging:
            callbacks?.onDragEnd()
        case .single where travel < 6:
            callbacks?.onTap()
        case .scrolling where travel < 6:
            callbacks?.onSecondaryTap()
        default:
            break
        }
        state = .idle
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { activeTouches.removeValue(forKey: ObjectIdentifier(touch)) }
        if state == .dragging { callbacks?.onDragEnd() }
        state = .idle
    }

    private func centroidOfTouches() -> CGPoint {
        guard !activeTouches.isEmpty else { return lastPoint }
        let points = activeTouches.values.map { $0.location(in: self) }
        return CGPoint(x: points.map(\.x).reduce(0, +) / CGFloat(points.count), y: points.map(\.y).reduce(0, +) / CGFloat(points.count))
    }
}
