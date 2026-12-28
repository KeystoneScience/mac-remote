import SwiftUI
import UIKit

/// Live control of the Mac. Full screen it's nothing but the Mac's picture, to the edges of the display.
/// Folded like a laptop, an iPhone Duo shows the Mac above the fold and a keyboard and trackpad below it.
/// Other iPhones get the same keyboard and trackpad under the picture in portrait.
struct RemoteDesktopView: View {
    var isLinux = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = RemoteDesktopModel()
    @StateObject private var viewport = ViewportController()
    @State private var gate = TinyComputerModeGate()
    @State private var isAuthorized = false
    @State private var isAuthorizing = false
    @State private var authorizationError: String?

    @AppStorage("live.pointerMode") private var pointerMode = PointerMode.trackpad
    @AppStorage("live.deck.portrait") private var deckInPortrait = true
    @AppStorage("live.controls.left") private var controlsOnLeft = false
    @State private var keysInLandscape = false
    @State private var deckTab = DeckTab.keyboard
    @State private var controlsExpanded = true
    @State private var collapseTask: Task<Void, Never>?
    @State private var systemKeyboard = false
    @State private var keyboardTop: CGFloat?
    @State private var message: String?
    @State private var messageTask: Task<Void, Never>?

    private enum DeckTab { case keyboard, trackpad }

    var body: some View {
        GeometryReader { safe in
          // iOS only reports folds and cameras inside the asking view, so ask from the whole display.
          GeometryReader { display in
            let layout = DeckLayout(
                size: display.size, insets: safe.safeAreaInsets,
                fold: Self.fold(in: display), cameras: Self.cameras(in: display), video: model.videoSize,
                deckInPortrait: deckInPortrait, keysInLandscape: keysInLandscape)
            ZStack(alignment: .topLeading) {
                Color.black
                screen(layout)
                    .frame(width: layout.screen.width, height: layout.screen.height)
                    .offset(x: layout.screen.minX, y: layout.screen.minY)
                if let deck = layout.deck {
                    deckView(layout, height: deck.height)
                        .frame(width: deck.width, height: deck.height)
                        .offset(x: deck.minX, y: deck.minY)
                        .transition(.opacity)
                }
                if layout.deck == nil || layout.isOverlay { floatingControls(layout) }
                if systemKeyboard, let keyboardTop { keyRow(layout, top: keyboardTop) }
            }
            .animation(.smooth(duration: 0.3), value: layout)
          }
          .ignoresSafeArea()
        }
        .ignoresSafeArea(.keyboard)
        .background(Color.black.ignoresSafeArea())
        .background {
            SystemKeyboard(isActive: $systemKeyboard, onText: { model.type($0) }, onDelete: { model.key(51) })
                .frame(width: 1, height: 1)
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .all)
        .preferredColorScheme(.dark)
        .task { await authorizeAndStart() }
        .onAppear { scheduleCollapse() }
        .onChange(of: pointerMode, initial: true) { _, mode in
            model.isViewOnly = mode == .viewOnly
            if mode == .viewOnly { systemKeyboard = false }
        }
        .onDisappear { stop() }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            // Closing the Face ID prompt also makes the app active; don't ask again until Unlock is tapped.
            case .active: if authorizationError == nil { Task { await authorizeAndStart() } }
            case .background:
                stop()
                authorizationError = nil
            default: break
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            withAnimation(.smooth(duration: 0.25)) { keyboardTop = frame.minY }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardTop = nil
        }
    }

    /// The fold, when the phone is actually bent. Flat or on other iPhones there isn't one.
    private static func fold(in proxy: GeometryProxy) -> CGRect? {
        guard #available(iOS 27.1, *),
              let region = proxy.reservedRegions(kind: .division).first(where: \.isActive) else { return nil }
        return region.frame
    }

    /// Where cameras sit in the display. Nil when iOS can't say, so the whole safe area has to be respected.
    private static func cameras(in proxy: GeometryProxy) -> [CGRect]? {
        guard #available(iOS 27.1, *) else { return nil }
        return proxy.reservedRegions(kind: .occlusion).map(\.frame)
    }

    // MARK: Session

    private func authorizeAndStart() async {
        // The Face ID prompt itself makes the app briefly inactive, so this can be called again mid-prompt.
        guard scenePhase == .active, !isAuthorized, !isAuthorizing else { return }
        isAuthorizing = true
        defer { isAuthorizing = false }
        #if targetEnvironment(simulator)
        let needsUnlock = ProcessInfo.processInfo.environment["MACREMOTE_BASE_URL"] == nil
        #else
        let needsUnlock = true
        #endif
        do {
            if needsUnlock { try await gate.requireUnlock() }
            isAuthorized = true
            authorizationError = nil
            model.start()
        } catch {
            authorizationError = error.localizedDescription
        }
    }

    private func stop() {
        model.stop()
        gate.leave()
        isAuthorized = false
        systemKeyboard = false
    }

    // MARK: Screen

    private var touchStyle: RemoteTouchView.Style {
        if pointerMode == .viewOnly { return .viewOnly }
        return pointerMode == .touch || (model.isLegacy && !isLinux) ? .direct : .trackpad
    }

    private func screen(_ layout: DeckLayout) -> some View {
        var insets = layout.screenInsets
        if let keyboardTop, systemKeyboard {
            insets.bottom = max(insets.bottom, layout.screen.maxY - keyboardTop + 44)
        }
        return RemoteViewport(model: model, controller: viewport, style: touchStyle, clearInsets: insets) {
            if controlsExpanded { withAnimation(.smooth(duration: 0.2)) { controlsExpanded = false } }
        }
        .overlay { statusOverlay }
        .overlay(alignment: .top) {
            if let text = model.inputError ?? message {
                Text(text)
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(model.inputError == nil ? AnyShapeStyle(.regularMaterial) : AnyShapeStyle(Color.red.opacity(0.85)), in: Capsule())
                    .padding(.top, max(insets.top, 12)).padding(.horizontal, 20)
                    .allowsHitTesting(false)
            }
        }
        .foregroundStyle(.white)
    }

    @ViewBuilder private var statusOverlay: some View {
        if let authorizationError {
            notice("faceid", authorizationError, button: "Unlock") { Task { await authorizeAndStart() } }
        } else {
            switch model.phase {
            case .live where model.displayAsleep, .connecting where model.displayAsleep:
                displayOffNotice
            case .live:
                EmptyView()
            case .idle, .connecting:
                ProgressView("Connecting to \(MacRemote.selectedProfile.name)…").tint(.white)
                    .padding(18).background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 16))
            case .failed(let text):
                notice("wifi.exclamationmark", text, button: "Try again") { model.reconnect() }
            case .replaced(let text):
                notice("rectangle.on.rectangle", text, button: "Use here") { model.reconnect() }
            }
        }
    }

    private var displayOffNotice: some View {
        VStack(spacing: 14) {
            Label("The Mac's display is off", systemImage: "moon.zzz.fill").font(.subheadline.weight(.medium))
            Button { model.wakeDisplay() } label: {
                ZStack {
                    Label("Wake Display", systemImage: "sun.max.fill").opacity(model.isWakingDisplay ? 0 : 1)
                    if model.isWakingDisplay { ProgressView().tint(.white) }
                }
                .font(.headline).frame(minWidth: 160, minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isWakingDisplay)
            .accessibilityLabel(model.isWakingDisplay ? "Waking display" : "Wake Display")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.75))
    }

    private func notice(_ symbol: String, _ text: String, button: String, action: @escaping () -> Void) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.title2)
            Text(text).font(.footnote).multilineTextAlignment(.center)
            HStack {
                Button("Close") { dismiss() }.buttonStyle(.bordered)
                Button(button, action: action).buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(maxWidth: 320)
        .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 16))
        .padding(12)
    }

    // MARK: Full-screen controls

    private func floatingControls(_ layout: DeckLayout) -> some View {
        HStack(spacing: 2) {
            if controlsExpanded {
                iconButton("xmark", "Close") { dismiss() }
                iconButton(layout.isOverlay ? "keyboard.chevron.compact.down" : "keyboard", "Mac keyboard") { toggleDeck(layout) }
                iconButton("character.cursor.ibeam", "iPhone keyboard") { systemKeyboard.toggle() }.disabled(pointerMode == .viewOnly)
                iconButton(viewport.isZoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                           viewport.isZoomed ? "Fit whole screen" : "Fill display") { viewport.toggleFill() }
                moreMenu
            } else {
                iconButton("ellipsis", "Show controls") {
                    withAnimation(.smooth(duration: 0.2)) { controlsExpanded = true }
                    scheduleCollapse()
                }
                .opacity(0.55)
            }
        }
        .foregroundStyle(.white)
        .background(.ultraThinMaterial, in: Capsule())
        .gesture(DragGesture(minimumDistance: 20, coordinateSpace: .global).onEnded { drag in
            withAnimation(.smooth) { controlsOnLeft = drag.location.x < layout.size.width / 2 }
        })
        .padding(.leading, max(layout.insets.leading, 14))
        .padding(.trailing, max(layout.insets.trailing, 14))
        .padding(.top, max(layout.insets.top, 14))
        .frame(width: layout.size.width, alignment: controlsOnLeft ? .leading : .trailing)
    }

    private func scheduleCollapse() {
        collapseTask?.cancel()
        collapseTask = Task {
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            withAnimation(.smooth(duration: 0.3)) { controlsExpanded = false }
        }
    }

    private func toggleDeck(_ layout: DeckLayout) {
        systemKeyboard = false
        if layout.isLandscape { keysInLandscape.toggle() } else { deckInPortrait.toggle() }
        controlsExpanded = true
        scheduleCollapse()
    }

    private func iconButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 16, weight: .semibold)).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }

    private var trackpadHint: String {
        if model.isLegacy && !isLinux { return "Update the Mac agent to use the trackpad" }
        let basics = "Tap to click · hold to drag\nTwo fingers to scroll or right-click"
        return basics + (isLinux ? "\n⌥ is Alt · ⌘ is Super" : "\nThree fingers to switch desktops")
    }

    private var moreMenu: some View {
        Menu {
            Picker("Touch", selection: $pointerMode) {
                Label("Trackpad", systemImage: "rectangle.and.hand.point.up.left").tag(PointerMode.trackpad)
                Label("Touch the screen directly", systemImage: "hand.tap").tag(PointerMode.touch)
                Label("View only", systemImage: "eye").tag(PointerMode.viewOnly)
            }
            if model.hasSound {
                Picker(selection: $model.soundMode) {
                    ForEach(SoundMode.allCases) { Text($0.title).tag($0) }
                } label: {
                    Label("Sound", systemImage: "speaker.wave.2")
                }
                .pickerStyle(.menu)
            }
            if isLinux {
                Button("Switch apps (Alt Tab)", systemImage: "square.on.square") { model.key(48, modifiers: [.option]) }
                    .disabled(pointerMode == .viewOnly)
                Button("Reconnect", systemImage: "arrow.triangle.2.circlepath") { model.reconnect() }
            } else {
                Section {
                    Button("Copy Mac clipboard to iPhone", systemImage: "arrow.down.doc", action: pullClipboard)
                    Button("Send iPhone clipboard to Mac", systemImage: "arrow.up.doc", action: pushClipboard)
                }
                Section {
                    Button("Mission Control", systemImage: "rectangle.3.group") { model.swipe(.up) }
                    Button("Next desktop", systemImage: "arrow.right.square") { model.swipe(.left) }
                    Button("Previous desktop", systemImage: "arrow.left.square") { model.swipe(.right) }
                    Button("Switch to last app (⌘ Tab)", systemImage: "square.on.square") { model.key(48, modifiers: [.command]) }
                }
                .disabled(pointerMode == .viewOnly)
                Section {
                    Button("Spotlight (⌘ Space)", systemImage: "magnifyingglass") { model.key(49, modifiers: [.command]) }
                        .disabled(pointerMode == .viewOnly)
                    Button("Wake display", systemImage: "sun.max") { perform(.displayOn, "Waking the display") }
                    Button("Lock Mac", systemImage: "lock") { perform(.lock, "Mac locked") }
                    Button("Reconnect", systemImage: "arrow.triangle.2.circlepath") { model.reconnect() }
                }
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 16, weight: .semibold)).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("More")
        .disabled(!isAuthorized)
    }

    // MARK: Keyboard and trackpad

    private func deckView(_ layout: DeckLayout, height: CGFloat) -> some View {
        let insets = layout.deckInsets
        let available = height - insets.top - insets.bottom - (layout.isOverlay ? 0 : 44)
        let keysHeight = min(max(available * 0.56, 190), 270)
        let showsBoth = !layout.isOverlay && available - keysHeight >= 110
        let showsKeys = layout.isOverlay || showsBoth || deckTab == .keyboard
        return VStack(spacing: 6) {
            if !layout.isOverlay {
                HStack(spacing: 0) {
                    iconButton("xmark", "Close") { dismiss() }
                    if !showsBoth {
                        Picker("Controls", selection: $deckTab) {
                            Image(systemName: "keyboard").accessibilityLabel("Keyboard").tag(DeckTab.keyboard)
                            Image(systemName: "rectangle.and.hand.point.up.left").accessibilityLabel("Trackpad").tag(DeckTab.trackpad)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 160)
                    }
                    Spacer(minLength: 0)
                    iconButton("character.cursor.ibeam", "iPhone keyboard") { systemKeyboard.toggle() }.disabled(pointerMode == .viewOnly)
                    iconButton(viewport.isZoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                               viewport.isZoomed ? "Fit whole screen" : "Fill display") { viewport.toggleFill() }
                    if !layout.isFolded {
                        iconButton("rectangle.expand.vertical", "Full screen") { toggleDeck(layout) }
                    }
                    moreMenu
                }
                .frame(height: 38)
            }
            if pointerMode == .viewOnly {
                VStack(spacing: 14) {
                    Label("View only", systemImage: "eye").font(.headline)
                    Button("Allow Control") { pointerMode = .trackpad }.buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if showsKeys {
                MacKeyboard(model: model)
                    .frame(maxHeight: showsBoth ? keysHeight : .infinity)
                    .padding(.horizontal, 3)
            }
            if pointerMode != .viewOnly, showsBoth || !showsKeys {
                TrackpadSurface { model.handle($0, viewport: nil) }
                    .background {
                        RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(white: 0.13))
                            .overlay {
                                Text(trackpadHint)
                                    .font(.caption).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.55))
                            }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
            }
        }
        .foregroundStyle(.white)
        .padding(EdgeInsets(top: insets.top, leading: insets.leading, bottom: insets.bottom, trailing: insets.trailing))
        .background(layout.isOverlay ? AnyShapeStyle(.black.opacity(0.72)) : AnyShapeStyle(Color(white: 0.07)))
    }

    /// Modifiers and keys the iPhone keyboard doesn't have.
    private func keyRow(_ layout: DeckLayout, top: CGFloat) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                iconButton("keyboard.chevron.compact.down", "Hide keyboard") { systemKeyboard = false }
                ForEach(MacModifier.allCases) { modifier in
                    rowKey(modifier.symbol, modifier.rawValue, latch: model.latched[modifier]) { model.tapModifier(modifier) }
                }
                rowKey("esc", "Escape") { model.key(53) }
                rowKey("tab", "Tab") { model.key(48) }
                rowKey("←", "Left arrow") { model.key(123) }
                rowKey("↓", "Down arrow") { model.key(125) }
                rowKey("↑", "Up arrow") { model.key(126) }
                rowKey("→", "Right arrow") { model.key(124) }
            }
            .padding(.leading, max(layout.insets.leading, 8)).padding(.trailing, max(layout.insets.trailing, 8))
        }
        .foregroundStyle(.white)
        .frame(width: layout.size.width, height: 44)
        .background(.black.opacity(0.8))
        // Never over the picture when there's room below it.
        .offset(y: max(top - 44, layout.isOverlay ? 0 : layout.deck?.minY ?? 0))
    }

    private func rowKey(_ title: String, _ label: String, latch: RemoteDesktopModel.Latch? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 15, weight: .medium)).frame(minWidth: 38, minHeight: 34)
                .background(latch == nil ? Color(white: 0.22) : .blue, in: RoundedRectangle(cornerRadius: 7))
                .overlay { if latch == .locked { RoundedRectangle(cornerRadius: 7).stroke(.white, lineWidth: 1.5) } }
        }
        .accessibilityLabel(label)
        .accessibilityAddTraits(latch == nil ? [] : .isSelected)
    }

    // MARK: Actions

    private func say(_ text: String) {
        withAnimation { message = text }
        messageTask?.cancel()
        messageTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            withAnimation { message = nil }
        }
    }

    private func perform(_ action: MacAction, _ success: String) {
        Task {
            let snapshot = await MacRemote.perform(action)
            say(snapshot.error ?? snapshot.actionError ?? success)
        }
    }

    private func pullClipboard() {
        Task {
            do {
                let text = try await MacRemote.clipboard()
                if !text.isEmpty { MacRemote.setLocalClipboard(text) }
                say(text.isEmpty ? "The Mac's clipboard has no text" : "Copied to iPhone")
            } catch { say(MacRemote.describe(error)) }
        }
    }

    private func pushClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return say("The iPhone's clipboard has no text") }
        Task {
            do {
                try await MacRemote.setClipboard(text)
                say("Sent to Mac. Press ⌘V to paste.")
            } catch { say(MacRemote.describe(error)) }
        }
    }
}

enum PointerMode: String { case trackpad, touch, viewOnly }

/// Where the picture and the keyboard go. Everything is in full-display coordinates.
struct DeckLayout: Equatable {
    var size: CGSize
    var insets: EdgeInsets
    var cameras: [CGRect]?
    var screen: CGRect
    var deck: CGRect?
    /// The keyboard floats over the picture (landscape) instead of sitting beside it.
    var isOverlay = false
    var isFolded = false

    var isLandscape: Bool { size.width > size.height }

    init(size: CGSize, insets: EdgeInsets, fold: CGRect?, cameras: [CGRect]?, video: CGSize, deckInPortrait: Bool, keysInLandscape: Bool) {
        self.size = size
        self.insets = insets
        self.cameras = cameras
        let full = CGRect(origin: .zero, size: size)
        screen = full
        if let fold {
            isFolded = true
            if fold.width >= fold.height {
                // Like a laptop: the Mac stands up, the keyboard lies flat.
                screen = CGRect(x: 0, y: 0, width: size.width, height: fold.minY)
                deck = CGRect(x: 0, y: fold.maxY, width: size.width, height: max(size.height - fold.maxY, 0))
            } else {
                // Like a book.
                screen = CGRect(x: 0, y: 0, width: fold.minX, height: size.height)
                deck = CGRect(x: fold.maxX, y: 0, width: max(size.width - fold.maxX, 0), height: size.height)
            }
        } else if isLandscape {
            guard keysInLandscape else { return }
            isOverlay = true
            let height = min(230 + insets.bottom, size.height * 0.58)
            deck = CGRect(x: 0, y: size.height - height, width: size.width, height: height)
        } else if deckInPortrait {
            let ratio = video.width > 0 ? video.height / video.width : 0.625
            let height = min(size.width * ratio, size.height * 0.5)
            screen = CGRect(x: 0, y: insets.top, width: size.width, height: height)
            deck = CGRect(x: 0, y: screen.maxY, width: size.width, height: size.height - screen.maxY)
        }
    }

    /// Camera, rounded corners and the floating keyboard, relative to the picture's frame.
    var screenInsets: UIEdgeInsets {
        var result = UIEdgeInsets(top: max(insets.top - screen.minY, 0), left: max(insets.leading - screen.minX, 0),
                                  bottom: max(insets.bottom - (size.height - screen.maxY), 0),
                                  right: max(insets.trailing - (size.width - screen.maxX), 0))
        if isOverlay, let deck { result.bottom = deck.height }
        return result
    }

    var deckInsets: EdgeInsets {
        guard let deck else { return EdgeInsets() }
        // The side insets are there for the camera. Keys can use that space when no camera is beside them.
        let clearOfCameras = cameras.map { !$0.contains { $0.intersects(deck) } } ?? false
        return EdgeInsets(top: max(insets.top - deck.minY, 4),
                          leading: clearOfCameras ? 0 : max(insets.leading - deck.minX, 0),
                          bottom: max(insets.bottom - (size.height - deck.maxY), 0),
                          trailing: clearOfCameras ? 0 : max(insets.trailing - (size.width - deck.maxX), 0))
    }
}
