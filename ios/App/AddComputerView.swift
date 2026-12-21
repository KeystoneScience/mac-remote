import AVFoundation
import SwiftUI

/// Adds a Mac by scanning (or pasting) the code from `mac-agent/pair.sh`, or by typing its details.
struct AddComputerView: View {
    let onAdded: (MacRemoteProfile) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var scanning = false
    @State private var checking = false
    @State private var error: String?
    @State private var name = ""
    @State private var host = ""
    @State private var token = ""

    private static let commands = "git clone https://github.com/KeystoneScience/mac-remote.git\ncd mac-remote/mac-agent\nPHONE_HOST=my-iphone ./install.sh\n./pair.sh"

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    step(1, "Connect the new Mac to the same Tailscale account as this iPhone.")
                    step(2, "Install the Mac agent, then run ./pair.sh. In place of my-iphone, use this iPhone's Tailscale name.")
                    Text(Self.commands)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    ShareLink(item: Self.commands) { Label("Send these commands to the Mac", systemImage: "square.and.arrow.up") }
                    step(3, "Scan the code it shows.")
                } header: {
                    Text("On the new Mac")
                }

                Section {
                    Button { scan() } label: {
                        Label("Scan code", systemImage: "qrcode.viewfinder")
                            .font(.headline).foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.borderedProminent)
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                    PasteButton(payloadType: String.self) { items in
                        guard let text = items.first else { return }
                        Task { @MainActor in add { try PairingCode.profile(from: text) } }
                    }
                    .frame(maxWidth: .infinity)
                    if checking {
                        HStack { ProgressView(); Text("Checking the Mac…").foregroundStyle(.secondary) }
                    }
                    if let error {
                        Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.subheadline)
                    }
                }
                .disabled(checking)

                Section {
                    DisclosureGroup("Enter details yourself") {
                        TextField("Name", text: $name)
                        TextField("Tailscale address (100.x.y.z)", text: $host)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("Token", text: $token)
                        Button("Add") { add { try PairingCode.profile(name: name, host: host, token: token) } }
                            .disabled(host.isEmpty || token.isEmpty || checking)
                    }
                } footer: {
                    Text("The token is in ~/Library/Application Support/MacRemote/token on that Mac. It's saved in this iPhone's Keychain.")
                }
            }
            .navigationTitle("Add a computer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .sheet(isPresented: $scanning) {
                NavigationStack {
                    CodeScanner { text in
                        scanning = false
                        add { try PairingCode.profile(from: text) }
                    }
                    .ignoresSafeArea()
                    .overlay(alignment: .bottom) {
                        Text("Point at the code on the Mac").font(.subheadline.weight(.medium))
                            .padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial, in: Capsule()).padding(.bottom, 30)
                    }
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { scanning = false } } }
                }
            }
        }
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)").font(.caption.weight(.bold)).foregroundStyle(.white)
                .frame(width: 20, height: 20).background(Color.accentColor, in: Circle())
            Text(text).font(.subheadline)
        }
    }

    private func scan() {
        error = nil
        Task {
            if await AVCaptureDevice.requestAccess(for: .video) { scanning = true }
            else { error = "Allow the camera for Mac Remote in Settings, or paste the code instead." }
        }
    }

    /// Only saves a Mac that answers and accepts the token.
    private func add(_ make: () throws -> MacRemoteProfile) {
        guard !checking else { return }
        error = nil
        do {
            let profile = try make()
            checking = true
            Task {
                defer { checking = false }
                do {
                    _ = try await MacRemote.fetch("status", timeout: 10, profile: profile)
                    try ComputerStore.add(profile)
                    onAdded(profile)
                    dismiss()
                } catch { self.error = MacRemote.describe(error) }
            }
        } catch { self.error = MacRemote.describe(error) }
    }
}

private struct CodeScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let controller = ScannerController()
        controller.onCode = onCode
        return controller
    }

    func updateUIViewController(_ controller: ScannerController, context: Context) {}

    final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCode: ((String) -> Void)?
        private let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "macremote.scanner")
        private lazy var preview = AVCaptureVideoPreviewLayer(session: session)
        private var done = false

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera),
                  session.canAddInput(input) else { return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            preview.videoGravity = .resizeAspectFill
            view.layer.addSublayer(preview)
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview.frame = view.bounds
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            queue.async { [session] in session.startRunning() }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            queue.async { [session] in session.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !done, let text = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
            done = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            onCode?(text)
        }
    }
}
