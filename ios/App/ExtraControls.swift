import SwiftUI

/// Everything beyond the main controls. It all lives in More Controls, and any of it can be put on Home.
enum ExtraControl: String, CaseIterable, Identifiable {
    case media
    case webcam, screenshot, send, getClipboard, shortcuts
    case goDark, lock, keepAwake, displayOff, displayOn, playSound
    case sleep, restart, shutdown

    var id: Self { self }

    static let groups: [(title: String, controls: [ExtraControl])] = [
        ("Media", [.media]),
        ("See & send", [.webcam, .screenshot, .send, .getClipboard, .shortcuts]),
        ("Mac", [.goDark, .lock, .keepAwake, .displayOff, .displayOn, .playSound]),
        ("Power", [.sleep, .restart, .shutdown]),
    ]

    var title: String {
        switch self {
        case .media: "Media controls"
        case .webcam: "Webcam"
        case .screenshot: "Screenshot"
        case .send: "Send text or link"
        case .getClipboard: "Get Mac clipboard"
        case .shortcuts: "Mac Shortcuts"
        case .goDark: "Go dark & watch"
        case .lock: "Lock"
        case .keepAwake: "Keep awake"
        case .displayOff: "Turn display off"
        case .displayOn: "Wake display"
        case .playSound: "Find my Mac"
        case .sleep: "Sleep"
        case .restart: "Restart"
        case .shutdown: "Shut down"
        }
    }

    var symbol: String {
        switch self {
        case .media: "playpause.fill"
        case .webcam: "web.camera.fill"
        case .screenshot: "camera.viewfinder"
        case .send: "paperplane.fill"
        case .getClipboard: "arrow.down.doc.fill"
        case .shortcuts: "square.2.layers.3d.fill"
        case .goDark: "moon.fill"
        case .lock: "lock.fill"
        case .keepAwake: "cup.and.saucer.fill"
        case .displayOff: "display"
        case .displayOn: "sun.max.fill"
        case .playSound: "speaker.wave.3.fill"
        case .sleep: "moon.zzz.fill"
        case .restart: "arrow.clockwise"
        case .shutdown: "power"
        }
    }

    // MARK: On Home

    static let homeKey = "home.controls.v1"

    static func onHome(_ saved: String) -> [ExtraControl] {
        let names = Set(saved.split(separator: ",").map(String.init))
        return allCases.filter { names.contains($0.rawValue) }
    }

    func toggled(in saved: String) -> String {
        var controls = Self.onHome(saved)
        if let index = controls.firstIndex(of: self) { controls.remove(at: index) } else { controls.append(self) }
        return controls.map(\.rawValue).joined(separator: ",")
    }
}

/// One of those controls as a list row. The same row is used on Home and in More Controls.
struct ExtraControlRow: View {
    @EnvironmentObject private var mac: MacController
    let control: ExtraControl

    var body: some View {
        switch control {
        case .media:
            MediaControls()
        case .webcam:
            button { mac.sheet = .camera }
        case .screenshot:
            button { mac.sheet = .screenshot }
        case .send:
            NavigationLink { SendToMacView() } label: { label }
        case .shortcuts:
            NavigationLink { ShortcutsView() } label: { label }
        case .getClipboard:
            button(pending: "clipboard") {
                mac.attempt("clipboard") {
                    let text = try await MacRemote.clipboard()
                    MacRemote.setLocalClipboard(text)
                    return text.isEmpty ? "Mac clipboard is empty" : "Copied to iPhone"
                }
            }
        case .goDark:
            Toggle(isOn: Binding(get: { mac.isWatching }, set: { $0 ? mac.goDark() : mac.stopWatching() })) { label }
                .disabled(mac.isPending("watch") || (!mac.isWatching && mac.status?.brightness == nil))
        case .lock:
            action(.lock, "Mac locked")
        case .keepAwake:
            Toggle(isOn: Binding(get: { mac.status?.keepAwake ?? false },
                                 set: { mac.perform($0 ? .keepAwakeOn : .keepAwakeOff) })) { label }
        case .displayOff:
            action(.displayOff, "Display off")
        case .displayOn:
            action(.displayOn, "Waking the display")
        case .playSound:
            action(.playSound, "Playing a sound on the Mac")
        case .sleep:
            button(pending: "power") { mac.powerConfirm = .sleep }
        case .restart:
            button(pending: "power", role: .destructive) { mac.powerConfirm = .restart }
        case .shutdown:
            button(pending: "power", role: .destructive) { mac.powerConfirm = .shutdown }
        }
    }

    private var label: some View { ExtraControlLabel(control: control) }

    private func action(_ action: MacAction, _ success: String) -> some View {
        button(pending: action.rawValue) { mac.perform(action, success: success) }
    }

    private func button(pending: String? = nil, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            HStack {
                label
                Spacer()
                if let pending, mac.isPending(pending) { ProgressView() }
            }
            .contentShape(Rectangle())
        }
        .foregroundStyle(role == .destructive ? Color.red : .primary)
    }
}

struct ExtraControlLabel: View {
    let control: ExtraControl

    var body: some View {
        Label {
            Text(control.title)
        } icon: {
            Image(systemName: control.symbol)
                .foregroundStyle([.restart, .shutdown].contains(control) ? Color.red : .accentColor)
        }
    }
}

struct MediaControls: View {
    @EnvironmentObject private var mac: MacController

    var body: some View {
        VStack(spacing: 12) {
            if let info = mac.nowPlaying, info.title != nil {
                NowPlayingCard(info: info, fetchedAt: mac.nowPlayingFetchedAt)
            }
            HStack(spacing: 10) {
                button("backward.fill", "Previous track", .previousTrack)
                button(mac.nowPlaying?.playing == true ? "pause.fill" : mac.isPlaying ? "play.fill" : "playpause.fill",
                       mac.nowPlaying?.playing == true ? "Pause" : "Play", .playPause)
                button("forward.fill", "Next track", .nextTrack)
            }
        }
        .padding(.vertical, 4)
    }

    private func button(_ symbol: String, _ name: String, _ action: MacAction) -> some View {
        Button { mac.media(action) } label: {
            Image(systemName: symbol).font(.title3).frame(maxWidth: .infinity, minHeight: 36)
        }
        .buttonStyle(.bordered)
        .tint(.primary)
        .accessibilityLabel(name)
    }
}

private struct HomeMenu: ViewModifier {
    @AppStorage(ExtraControl.homeKey) private var saved = ""
    let control: ExtraControl

    func body(content: Content) -> some View {
        let shown = ExtraControl.onHome(saved).contains(control)
        content.contextMenu {
            Button(shown ? "Remove from Home" : "Show on Home", systemImage: shown ? "minus.circle" : "plus.circle") {
                withAnimation { saved = control.toggled(in: saved) }
            }
        }
    }
}

extension View {
    /// Hold the row to put it on Home or take it off.
    func homeMenu(_ control: ExtraControl) -> some View { modifier(HomeMenu(control: control)) }
}

struct MoreControlsSections: View {
    var body: some View {
        ForEach(ExtraControl.groups, id: \.title) { group in
            Section(group.title) {
                ForEach(group.controls) { control in
                    ExtraControlRow(control: control).homeMenu(control)
                }
            }
        }
    }
}

private struct ReadableWidth: ViewModifier {
    @State private var margin: CGFloat?

    func body(content: Content) -> some View {
        content
            .contentMargins(.horizontal, margin, for: .scrollContent)
            .onGeometryChange(for: CGFloat?.self) { $0.size.width > 700 ? ($0.size.width - 640) / 2 : nil } action: { margin = $0 }
    }
}

extension View {
    /// Keeps a list's rows from stretching across a wide screen.
    func readableWidth() -> some View { modifier(ReadableWidth()) }
}

struct MoreControlsView: View {

    var body: some View {
        List {
            Section {} header: {
                Text("Hold any of these to show it on Home too.").font(.footnote).textCase(nil)
            }
            MoreControlsSections()
        }
        .readableWidth()
        .navigationTitle("More Controls")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct SendToMacView: View {
    @EnvironmentObject private var mac: MacController
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        List {
            Section {
                HStack(alignment: .firstTextBaseline) {
                    TextField("Text or link", text: $text, axis: .vertical)
                        .lineLimit(3...10)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused)
                    PasteButton(payloadType: String.self) { strings in
                        Task { @MainActor in text = strings.first ?? "" }
                    }
                    .labelStyle(.iconOnly)
                    .buttonBorderShape(.circle)
                    .controlSize(.small)
                }
            }
            Section {
                button("Copy to the Mac's clipboard", "doc.on.clipboard", disabled: text.isEmpty) {
                    try await MacRemote.setClipboard(text)
                    return "Copied to Mac clipboard"
                }
                button("Open link on the Mac", "safari", disabled: webURL == nil) {
                    guard let webURL else { return "" }
                    try await MacRemote.open(webURL)
                    return "Opened on Mac"
                }
                button("Say it out loud", "waveform", disabled: text.isEmpty) {
                    try await MacRemote.say(text)
                    return "Speaking on Mac"
                }
            } footer: {
                Text("In the Shortcuts app, “Copy to Mac Clipboard” and “Open Link on Mac” can go in the share sheet.")
            }
        }
        .readableWidth()
        .navigationTitle("Send to Mac")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { focused = true }
    }

    private var webURL: URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased()), url.host() != nil else { return nil }
        return url
    }

    private func button(_ title: String, _ symbol: String, disabled: Bool, _ work: @escaping () async throws -> String) -> some View {
        Button { mac.attempt(title, work) } label: {
            HStack {
                Label(title, systemImage: symbol)
                Spacer()
                if mac.isPending(title) { ProgressView() }
            }
        }
        .disabled(disabled)
    }
}
