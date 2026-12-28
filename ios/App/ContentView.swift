import SwiftUI

/// Home: which Mac, and what you do with it most. Everything else is in More Controls.
struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var mac = MacController()
    @ObservedObject private var router = AlertRouter.shared
    @AppStorage(ExtraControl.homeKey) private var onHome = ""
    @State private var path: [Page] = []
    @State private var renaming: MacRemoteProfile?
    @State private var newName = ""
    @State private var removing: MacRemoteProfile?
    @State private var alerts: Alerts?
    /// An open iPhone Duo, an iPad or a phone on its side: two columns, so nothing stretches.
    @State private var isWide = false

    private enum Page: Hashable { case details, more, linux(LinuxTool) }

    private struct Alerts: Identifiable {
        let id = UUID()
        var profile: MacRemoteProfile
        var focusID: String?
    }

    private struct Poll: Equatable {
        var id: String
        var active: Bool
    }

    private var isActive: Bool { scenePhase == .active && !mac.showsLive }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if isWide && !mac.isLinux {
                    // Split at the middle of the display, so the gap sits on the Duo's fold. Its clock and
                    // toolbar take space on one side only, so that isn't the middle of the safe area.
                    GeometryReader { space in
                        let insets = space.safeAreaInsets
                        let middle = (space.size.width + insets.leading + insets.trailing) / 2 - insets.leading
                        HStack(spacing: 0) {
                            List { mainSections }.contentMargins(.trailing, 14, for: .scrollContent).frame(width: middle)
                            List { MoreControlsSections() }.contentMargins(.leading, 14, for: .scrollContent)
                        }
                    }
                } else {
                    List {
                        mainSections
                        if !mac.isLinux { extras }
                    }
                }
            }
            .listSectionSpacing(14)
            .overlay {
                if mac.profiles.isEmpty { WelcomeView { mac.sheet = .addComputer } }
            }
            .navigationTitle(mac.profiles.isEmpty ? "" : "Mac Remote")
            .navigationDestination(for: Page.self) { page in
                switch page {
                case .details: MacDetailsView()
                case .more: MoreControlsView()
                case .linux(let tool): LinuxDestination(tool: tool, profile: mac.profile).id(mac.profile.id)
                }
            }
            .toolbar {
                if !mac.profiles.isEmpty && !mac.isLinux {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button("Alerts", systemImage: "bell") { alerts = Alerts(profile: mac.profile) }
                        Button("Settings", systemImage: "gearshape") { mac.sheet = .settings }
                    }
                }
            }
            .navigationBarTitleDisplayMode(isWide ? .inline : .large)
            .refreshable { await mac.refreshAll() }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width >= 740 } action: { isWide = $0 }
        .overlay(alignment: .bottom) { ToastView() }
        .modifier(Presentations(mac: mac))
        .sheet(item: $alerts) { AlertHistoryView(profile: $0.profile, focusID: $0.focusID) }
        .alert("Rename computer", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { profile in
            TextField("Name", text: $newName)
            Button("Save") { mac.rename(profile, to: newName) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(removing.map { "Remove \($0.name)?" } ?? "",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { profile in
            Button("Remove", role: .destructive) { mac.remove(profile) }
        } message: { _ in
            Text("This only removes it from this iPhone. The Mac keeps running its agent, and you can add it again.")
        }
        .environmentObject(mac)
        .onReceive(router.$tapped) { tapped in
            guard let tapped else { return }
            router.tapped = nil
            let sender = mac.profiles.first { $0.host == tapped.host } ?? mac.profile
            path = []
            mac.select(sender)
            mac.sheet = nil
            alerts = Alerts(profile: sender, focusID: tapped.eventID)
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await PushRegistration.uploadSaved() }
        }
        // Keeps what's on screen true: the selected Mac often, the others now and then.
        .task(id: Poll(id: mac.selectedID, active: isActive)) {
            guard isActive else { return }
            var round = 0
            while !Task.isCancelled {
                if round % 6 == 0 { await mac.refreshAll() } else { await mac.refresh(mac.profile) }
                round += 1
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .task(id: Poll(id: mac.selectedID, active: isActive && mac.sheet == nil && !mac.profiles.isEmpty)) {
            guard isActive, mac.sheet == nil, !mac.profiles.isEmpty else { return }
            while !Task.isCancelled {
                await mac.loadNowPlaying()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        #if targetEnvironment(simulator)
        .onAppear {
            let environment = ProcessInfo.processInfo.environment
            if environment["MACREMOTE_OPEN_LIVE"] != nil { mac.showsLive = true }
            if environment["MACREMOTE_OPEN"] == "alerts" { alerts = Alerts(profile: mac.profile) }
        }
        #endif
    }

    @ViewBuilder private var mainSections: some View {
        computers
        if mac.isLinux {
            LinuxDashboard(profile: mac.profile) { path.append(.linux($0)) }.id(mac.profile.id)
        }
        mainControls
        if mac.isWatching { watchOptions }
        if !mac.isLinux || mac.status?.volume != nil { sliders }
    }

    // MARK: Which Mac

    private var computers: some View {
        Section {
            ComputerPicker(profiles: mac.profiles, selectedID: mac.profile.id, snapshots: mac.snapshots,
                           onSelect: { mac.select($0) },
                           onDetails: { mac.select($0); path = [.details] },
                           onAdd: { mac.sheet = .addComputer },
                           onRename: { newName = $0.name; renaming = $0 },
                           onRemove: { removing = $0 })
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
        } footer: {
            Button { path = [.details] } label: {
                HStack(spacing: 5) {
                    Image(systemName: summary.symbol)
                    Text(summary.text).multilineTextAlignment(.leading)
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                }
                .font(.subheadline)
                .foregroundStyle(summary.warning ? Color.orange : Color(.secondaryLabel))
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows details")
        }
    }

    /// The one thing most worth knowing about the selected Mac.
    private var summary: (symbol: String, text: String, warning: Bool) {
        let snapshot = mac.snapshot
        if snapshot.lastAttempt == nil { return ("ellipsis", "Checking…", false) }
        if snapshot.error != nil {
            let ago = snapshot.lastSync.map { " · Last seen \($0.formatted(.relative(presentation: .named)))" } ?? ""
            return ("wifi.slash", "Can't reach " + mac.profile.name + ago, true)
        }
        guard let status = snapshot.status else { return ("ellipsis", "Checking…", false) }
        if status.isLinux { return ("server.rack", "Linux · " + status.desktopDescription, false) }
        if !status.missingPermissions.isEmpty { return ("exclamationmark.triangle.fill", "Needs permission on the Mac", true) }
        let lock = status.locked ? "Locked" : "Unlocked"
        let detail = status.battery?.powerDescription ?? status.activityDescription
        return (status.locked ? "lock.fill" : "lock.open.fill", [lock, detail].compactMap { $0 }.joined(separator: " · "), false)
    }

    // MARK: What you do most

    private var mainControls: some View {
        Section {
            VStack(spacing: 10) {
                if mac.hasDesktop {
                    liveButton
                }
                if mac.isLinux {
                    MediaControls()
                    if mac.hasDesktop {
                        Button { mac.sheet = .screenshot } label: {
                            Label("Screenshot", systemImage: "camera.viewfinder")
                                .frame(maxWidth: .infinity, minHeight: 36)
                        }
                        .buttonStyle(.bordered)
                    }
                } else {
                    WidgetButtonsCard()
                }
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        } footer: {
            if !mac.isLinux { Text("Hold a button to change it here and on your widget.") }
        }
    }

    private var liveButton: some View {
        Button { mac.showsLive = true } label: {
            Label(mac.isLinux ? "Control Linux" : "Control Mac", systemImage: "cursorarrow.rays")
                .font(.headline).foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 54)
                .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(PressStyle())
    }

    private var watchOptions: some View {
        Section {
            if !mac.widgetButtons.contains(.darkWatch) {
                Button("Stop watching", systemImage: "stop.fill", role: .destructive) { mac.stopWatching() }
                    .disabled(mac.isPending("watch"))
            }
            Toggle(isOn: Binding(get: { true }, set: { if !$0 { mac.stopWatching() } })) {
                Label("Notify me if it changes", systemImage: "bell.badge.fill")
            }
            Toggle(isOn: Binding(get: { mac.status?.brightnessWatch?.attachPhoto ?? true }, set: { mac.setWatch(attachPhoto: $0) })) {
                Label("Include webcam photo", systemImage: "web.camera.fill")
            }
            Toggle(isOn: Binding(get: { mac.status?.brightnessWatch?.lockOnChange ?? false }, set: { mac.setWatch(lockOnChange: $0) })) {
                Label("Lock when it changes", systemImage: "lock.fill")
            }
        } footer: {
            if let alert = mac.status?.brightnessWatch?.lastAlert {
                Text("Changed from \(alert.from)% to \(alert.to)% at \(alert.at.formatted(date: .omitted, time: .shortened)).").foregroundStyle(.orange)
            } else if mac.status?.phoneAlerts == false {
                Text("Alerts can't reach this iPhone yet. See Settings.").foregroundStyle(.orange)
            } else {
                Text("Unlocking the Mac in person also stops watching.")
            }
        }
    }

    private var sliders: some View {
        Section {
            if mac.status?.brightness != nil {
                LevelSlider(level: .brightness, name: "Brightness") {
                    Image(systemName: "sun.max.fill").foregroundStyle(Color(.secondaryLabel)).frame(width: 32, height: 44)
                }
            }
            LevelSlider(level: .volume, name: "Volume") {
                let muted = mac.status?.muted == true
                Button { mac.perform(.mute) } label: {
                    Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .foregroundStyle(muted ? Color.orange : Color(.secondaryLabel))
                        .frame(width: 32, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(muted ? "Unmute" : "Mute")
            }
        }
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 2, leading: 14, bottom: 2, trailing: 16))
        .disabled(mac.status == nil)
    }

    // MARK: Everything else

    private var extras: some View {
        let chosen = ExtraControl.onHome(onHome)
        return Section {
            if mac.isPlaying || chosen.contains(.media) { MediaControls().homeMenu(.media) }
            ForEach(chosen.filter { $0 != .media }) { ExtraControlRow(control: $0).homeMenu($0) }
            NavigationLink(value: Page.more) {
                Label("More Controls", systemImage: "ellipsis.circle.fill")
            }
        }
    }
}

/// Screens and confirmations any control can ask for.
private struct Presentations: ViewModifier {
    @ObservedObject var mac: MacController

    func body(content: Content) -> some View {
        content
            .sheet(item: $mac.sheet) { sheet in
                switch sheet {
                case .camera: CameraView()
                case .screenshot: ScreenshotView()
                case .settings: SettingsView().environmentObject(mac)
                case .addComputer:
                    AddComputerView { profile in
                        mac.reloadProfiles()
                        mac.select(profile)
                        mac.show("Added \(profile.name)")
                        Task { await PushRegistration.uploadSaved() }
                    }
                }
            }
            .fullScreenCover(isPresented: $mac.showsLive) { RemoteDesktopView(isLinux: mac.isLinux) }
            .confirmationDialog(
                mac.powerConfirm.map { "\($0.title) \(mac.profile.name)?" } ?? "",
                isPresented: Binding(get: { mac.powerConfirm != nil }, set: { if !$0 { mac.powerConfirm = nil } }),
                titleVisibility: .visible, presenting: mac.powerConfirm
            ) { action in
                Button(action.title, role: action == .sleep ? nil : .destructive) { mac.power(action) }
                Button("Cancel", role: .cancel) {}
            } message: { action in
                Text(action.warning)
            }
    }
}

private struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.7 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

private struct LevelSlider<Icon: View>: View {
    @EnvironmentObject private var mac: MacController
    let level: MacController.Level
    let name: String
    @ViewBuilder let icon: Icon

    var body: some View {
        let value = mac.level(level)
        HStack(spacing: 8) {
            icon
            Slider(value: Binding(get: { value }, set: { mac.drag(level, to: $0) }), in: 0...100) { mac.setDragging(level, $0) }
                .accessibilityLabel(name)
                .accessibilityValue("\(Int(value.rounded())) percent")
            Text("\(Int(value.rounded()))%")
                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                .frame(minWidth: 44, alignment: .trailing)
        }
    }
}

/// What a new install shows until the first computer is added.
struct WelcomeView: View {
    let onAdd: () -> Void

    var body: some View {
        VStack(spacing: 24) {
            Image(systemName: "laptopcomputer.and.iphone").font(.system(size: 60)).foregroundStyle(.tint)
            VStack(spacing: 8) {
                Text("Control your Mac from here").font(.title2.bold()).multilineTextAlignment(.center)
                Text("See its screen, use its keyboard and trackpad, lock it, and more.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Button(action: onAdd) {
                Label("Add your Mac", systemImage: "plus").font(.headline).foregroundStyle(.white).frame(maxWidth: 280, minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            Text("Uses Tailscale to connect privately. There's no Mac Remote account.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
    }
}
