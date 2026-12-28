import SwiftUI

/// Everything the Mac reports about itself, and how the iPhone reaches it.
struct MacDetailsView: View {
    @EnvironmentObject private var mac: MacController

    var body: some View {
        let status = mac.status
        List {
            if let error = mac.snapshot.error {
                Section { Label(error, systemImage: "wifi.slash").foregroundStyle(.orange) }
            }
            if let missing = status?.missingPermissions, !missing.isEmpty { permissions(missing) }
            Section {
                if let battery = status?.battery {
                    LabeledContent { Text("\(battery.percent)%") } label: {
                        Label("Battery", systemImage: battery.symbolName)
                        Text(battery.powerDescription)
                    }
                }
                if let status {
                    if status.isLinux {
                        row("Linux", "server.rack", status.desktopDescription)
                    } else {
                        row("Screen", status.locked ? "lock.fill" : "lock.open.fill", status.locked ? "Locked" : "Unlocked")
                    }
                    row("Activity", "person.fill", status.activityDescription)
                    row("Front app", "macwindow", status.frontApp)
                    row("Wi-Fi", "wifi", status.wifi)
                    row("Storage", "internaldrive.fill", status.diskDescription)
                    if status.cameraActive == true { row("Webcam", "web.camera.fill", "In use by Mac Remote") }
                }
            } footer: {
                if let lastSync = mac.snapshot.lastSync {
                    Text("Updated \(lastSync.formatted(.relative(presentation: .named)))")
                }
            }
            Section("Connection") {
                LabeledContent("Tailscale address", value: mac.profile.host).textSelection(.enabled)
            }
        }
        .readableWidth()
        .navigationTitle(mac.profile.name)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await mac.refresh(mac.profile) }
    }

    @ViewBuilder private func row(_ title: String, _ symbol: String, _ value: String?) -> some View {
        if let value { LabeledContent { Text(value) } label: { Label(title, systemImage: symbol) } }
    }

    private func permissions(_ missing: [String]) -> some View {
        Section {
            ForEach(missing, id: \.self) { Label($0, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            Button { mac.perform(.requestPermissions, success: "Check your Mac for permission prompts") } label: {
                Label("Ask on the Mac", systemImage: "hand.raised.fill")
            }
        } header: {
            Text("Permissions needed")
        } footer: {
            Text("macOS asks on the Mac itself. Turn on “Mac Remote Agent” under System Settings → Privacy & Security for each item.")
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var mac: MacController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle(isOn: Binding(get: { mac.status?.batteryAlerts ?? true },
                                         set: { mac.perform($0 ? .batteryAlertsOn : .batteryAlertsOff) })) {
                        Label("Battery alerts", systemImage: "battery.25percent")
                    }
                    .disabled(mac.status == nil)
                    Button { mac.attempt("test-alert") {
                        try await MacRemote.sendTestAlert()
                        return "Test alert sent"
                    } } label: {
                        HStack {
                            Label("Send a test alert", systemImage: "bell.fill")
                            Spacer()
                            if mac.isPending("test-alert") { ProgressView() }
                        }
                    }
                    if mac.status?.phoneAlerts == false {
                        Label("This iPhone isn't registered for alerts yet. Allow notifications for Mac Remote in Settings, then reopen the app.",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                } header: {
                    Text("Alerts from \(mac.profile.name)")
                } footer: {
                    Text("At 20% and 10% when it's unplugged, and when it finishes charging.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .overlay(alignment: .bottom) { ToastView() }
        }
    }
}

struct ToastView: View {
    @EnvironmentObject private var mac: MacController

    var body: some View {
        ZStack {
            if let toast = mac.toast {
                Text(toast)
                    .font(.subheadline.weight(.medium)).multilineTextAlignment(.center)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.horizontal, 20).padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: mac.toast)
        .allowsHitTesting(false)
    }
}
