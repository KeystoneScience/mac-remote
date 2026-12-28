import SwiftUI
import SwiftTerm
import NIOSSH

struct SSHLoginSection: View {
    let profile: MacRemoteProfile
    let username: String
    let port: Int
    let hostKeys: [String]
    let keyOnly: Bool
    @Binding var connection: TerminalConnection?
    let settings: () -> Void
    @State private var password = ""
    @State private var key: NIOSSHPrivateKey?
    @State private var useKey = false
    @State private var copied = false
    @State private var error: String?
    @FocusState private var typingPassword: Bool

    private var account: String { "\(username)@\(profile.host):\(port)" }
    private var trusted: Set<NIOSSHPublicKey> {
        Set(hostKeys.compactMap { try? NIOSSHPublicKey(openSSHPublicKey: $0) })
    }

    var body: some View {
        Section {
            if keyOnly {
                Label("Sign in as \(username)", systemImage: "person.crop.circle")
                Label("This computer uses your iPhone key. No password needed.", systemImage: "key.fill")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                Button(action: settings) {
                    HStack {
                        Label(account, systemImage: "server.rack")
                            .font(.subheadline.monospaced()).foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "slider.horizontal.3")
                    }
                }
                .accessibilityLabel("SSH Settings, \(account)")
                Picker("Sign in with", selection: $useKey) {
                    Text("Password").tag(false)
                    Text("iPhone Key").tag(true)
                }
                .pickerStyle(.segmented)
            }
            if !keyOnly && useKey {
                keySetup
            } else if !keyOnly {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Linux password for \(username)").font(.subheadline.weight(.semibold))
                    SecureField("Enter password", text: $password)
                        .focused($typingPassword)
                        .textContentType(.password)
                        .submitLabel(.go)
                        .onSubmit { connect() }
                        .padding(12)
                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                }
                .padding(.vertical, 4)
            }
            if trusted.isEmpty {
                Label("No SSH host key was received. Check the Linux agent and SSH server.", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if let error { Text(error).foregroundStyle(.orange).font(.footnote) }
            Button(action: connect) {
                Label(keyOnly || useKey ? "Connect with iPhone Key" : "Sign In", systemImage: "terminal")
                    .font(.headline).frame(maxWidth: .infinity, minHeight: 34)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canConnect)
            if keyOnly { DisclosureGroup("Key setup") { keySetup } }
        } header: {
            Text(profile.name)
        } footer: {
            if !keyOnly && !useKey { Text("Enter your Linux account password. Mac Remote doesn’t save it.") }
        }
        .onChange(of: useKey) { _, _ in password = ""; copied = false; error = nil }
        .task(id: account) {
            password = ""
            copied = false
            key = nil
            error = nil
            do {
                key = try PhoneSSHKey.key(for: account, create: keyOnly)
                useKey = key != nil
            } catch { self.error = error.localizedDescription }
        }
    }

    @ViewBuilder private var keySetup: some View {
        Button {
            do {
                key = try PhoneSSHKey.key(for: account, create: true)
                if let key {
                    MacRemote.setLocalClipboard(String(openSSHPublicKey: key.publicKey) + " MacRemote")
                    copied = true
                }
            } catch { self.error = error.localizedDescription }
        } label: {
            Label(copied ? "Public Key Copied" : key == nil ? "Create & Copy Public Key" : "Copy Public Key",
                  systemImage: copied ? "checkmark" : "key")
        }
        Text("If this phone hasn’t been paired for SSH, add its public key to ~/.ssh/authorized_keys for \(username) on \(profile.name).")
            .font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
    }

    private var canConnect: Bool {
        !trusted.isEmpty && connection == nil && ((keyOnly || useKey) ? key != nil : !password.isEmpty)
    }

    private func connect() {
        guard canConnect else { return }
        typingPassword = false
        let method: NIOSSHUserAuthenticationOffer.Offer
        if (keyOnly || useKey), let key {
            method = .privateKey(.init(privateKey: key))
        } else {
            method = .password(.init(password: password))
        }
        password = ""
        let session = TerminalConnection(title: profile.name)
        connection = session
        session.start(host: profile.host, port: port, user: username, keys: trusted, method: method)
    }
}

@MainActor
final class TerminalConnection: NSObject, ObservableObject, Identifiable, @preconcurrency TerminalViewDelegate {
    enum Phase { case connecting, connected, closed(String) }
    let title: String
    let terminal = TerminalView(frame: CGRect(x: 0, y: 0, width: 360, height: 360),
                                font: .monospacedSystemFont(ofSize: 13, weight: .regular),
                                options: TerminalOptions(cursorStyle: .steadyBlock))
    @Published private(set) var phase: Phase = .connecting
    private var session: SSHSession?

    init(title: String) {
        self.title = title
        super.init()
        terminal.terminalDelegate = self
        terminal.nativeForegroundColor = .white
        terminal.nativeBackgroundColor = .black
        terminal.backgroundColor = .black
        terminal.keyboardAppearance = .dark
        terminal.accessibilityIdentifier = "SSH terminal"
    }

    func start(host: String, port: Int, user: String, keys: Set<NIOSSHPublicKey>,
               method: NIOSSHUserAuthenticationOffer.Offer) {
        let session = SSHSession { [weak self] event in
            guard let self, self.session != nil else { return }
            switch event {
            case .ready:
                self.phase = .connected
                if self.terminal.window != nil { _ = self.terminal.becomeFirstResponder() }
            case .output(let bytes):
                self.terminal.feed(byteArray: bytes[...])
            case .closed(let reason):
                self.session = nil
                _ = self.terminal.resignFirstResponder()
                self.phase = .closed(reason?.localizedDescription ?? "Session ended.")
            }
        }
        self.session = session
        session.resize(cols: terminal.getTerminal().cols, rows: terminal.getTerminal().rows)
        session.start(host: host, port: port, user: user, keys: keys, method: method)
    }

    func stop() {
        session?.close()
        session = nil
        _ = terminal.resignFirstResponder()
    }

    deinit { session?.close() }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        session?.resize(cols: newCols, rows: newRows)
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) { session?.send(Array(data)) }
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func clipboardRead(source: TerminalView) -> Data? { nil }
}

private struct TerminalSurface: UIViewRepresentable {
    let terminal: TerminalView
    func makeUIView(context: Context) -> TerminalView { terminal }
    func updateUIView(_ uiView: TerminalView, context: Context) {}
}

struct TerminalScreen: View {
    @ObservedObject var connection: TerminalConnection
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var confirming = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    if case .connected = connection.phase { confirming = true }
                    else { close() }
                } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Close terminal")
                Spacer()
                Label(connection.title, systemImage: "terminal").font(.headline).lineLimit(1)
                Spacer()
                Button {
                    let terminal = connection.terminal
                    if terminal.isFirstResponder { _ = terminal.resignFirstResponder() }
                    else { _ = terminal.becomeFirstResponder() }
                } label: {
                    Image(systemName: "keyboard").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Toggle keyboard")
            }
            .foregroundStyle(.white)
            Divider()
            TerminalSurface(terminal: connection.terminal)
                .padding(.horizontal, 5)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if case .connecting = connection.phase { ProgressView("Connecting…") }
                }
            if case .closed(let text) = connection.phase {
                VStack(spacing: 12) {
                    Text(text).font(.callout).multilineTextAlignment(.center)
                    Button("Back to Terminal", action: close).buttonStyle(.borderedProminent)
                }.padding()
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .privacySensitive()
        .overlay { if scene != .active { Color.black.ignoresSafeArea() } }
        .task {
            // A fast SSH server can answer before the cover enters the window hierarchy.
            try? await Task.sleep(for: .milliseconds(450))
            if !Task.isCancelled, case .connected = connection.phase { _ = connection.terminal.becomeFirstResponder() }
        }
        .onDisappear { connection.stop() }
        .onChange(of: scene) { _, phase in if phase == .background { close() } }
        .confirmationDialog("Disconnect from \(connection.title)?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive, action: close)
            Button("Cancel", role: .cancel) {}
        } message: { Text("Programs running in this shell may stop.") }
    }

    private func close() { connection.stop(); dismiss() }
}
