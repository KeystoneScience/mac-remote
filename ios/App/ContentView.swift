import SwiftUI
import UIKit

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedProfileID = MacRemote.selectedProfile.id
    @State private var snapshot = MacRemote.snapshot
    @State private var profiles = ComputerStore.profiles
    /// Last known state of the computers that aren't selected, for their cards.
    @State private var otherSnapshots: [String: MacSnapshot] = [:]
    @State private var showAddComputer = false
    @State private var renaming: MacRemoteProfile?
    @State private var newName = ""
    @State private var removing: MacRemoteProfile?
    @State private var busy = false
    @State private var showCamera = false
    @State private var showScreenshot = false
    @State private var showRemoteDesktop = false
    @State private var sendText = ""
    @State private var toast: String?
    /// Slider position while dragging; nil shows the Mac's reported brightness.
    @State private var brightnessDraft: Double?
    @State private var nowPlaying: NowPlayingDetail?
    @State private var nowPlayingFetchedAt = Date()
    @State private var powerConfirm: PowerAction?
    @State private var alertsSheet: AlertsSheet?
    @ObservedObject private var router = AlertRouter.shared

    private struct NowPlayingPoll: Equatable {
        var profileID: String
        var active: Bool
        var paused: Bool
    }

    private struct OthersPoll: Equatable {
        var ids: [String]
        var selectedID: String
        var active: Bool
    }

    private struct AlertsSheet: Identifiable {
        let id = UUID()
        var focusID: String?
    }

    private var status: MacStatus? { snapshot.status }
    private var selectedProfile: MacRemoteProfile {
        profiles.first(where: { $0.id == selectedProfileID }) ?? profiles.first ?? .none
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            List {
                Section {
                    ComputerPicker(profiles: profiles, selectedID: selectedProfile.id,
                                   snapshots: otherSnapshots.merging([selectedProfile.id: snapshot]) { $1 },
                                   onSelect: { selectedProfileID = $0.id },
                                   onAdd: { showAddComputer = true },
                                   onRename: { newName = $0.name; renaming = $0 },
                                   onRemove: { removing = $0 })
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                .listSectionSpacing(12)

                Section { StatusCard(profile: selectedProfile, snapshot: snapshot) }

                Section("Controls") {
                    Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                        GridRow {
                            actionButton("Lock", "lock.fill", .lock, tint: .blue)
                            actionButton(status?.muted == true ? "Unmute" : "Mute",
                                         status?.muted == true ? "speaker.wave.2.fill" : "speaker.slash.fill",
                                         .mute, tint: .orange, prominent: status?.muted == true)
                        }
                        GridRow {
                            actionButton("Vol −", "speaker.wave.1.fill", .volumeDown, tint: .secondary, prominent: false)
                            actionButton("Vol +", "speaker.wave.3.fill", .volumeUp, tint: .secondary, prominent: false)
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10))
                }

                brightnessSection.id("brightness")

                Section("Media") {
                    if let nowPlaying, nowPlaying.title != nil {
                        NowPlayingCard(info: nowPlaying, fetchedAt: nowPlayingFetchedAt)
                            .listRowSeparator(.hidden)
                    }
                    HStack(spacing: 10) {
                        mediaButton("backward.fill", .previousTrack)
                        mediaButton(nowPlaying?.playing == true ? "pause.fill"
                                    : nowPlaying?.title != nil ? "play.fill" : "playpause.fill", .playPause)
                        mediaButton("forward.fill", .nextTrack)
                    }
                    .listRowInsets(EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10))
                }

                Section {
                    Toggle(isOn: Binding(
                        get: { status?.keepAwake ?? false },
                        set: { on in perform(on ? .keepAwakeOn : .keepAwakeOff) })
                    ) {
                        Label("Keep Mac awake", systemImage: "cup.and.saucer.fill")
                    }
                    Button { perform(.displayOff, success: "Display off") } label: {
                        Label("Turn display off", systemImage: "display")
                    }
                    Button { perform(.displayOn, success: "Display wake requested") } label: {
                        Label("Wake display", systemImage: "sun.max.fill")
                    }
                    Button { perform(.playSound, success: "Playing sound on Mac") } label: {
                        Label("Play sound (find my Mac)", systemImage: "speaker.wave.3.fill")
                    }
                    HStack(spacing: 10) {
                        ForEach([PowerAction.sleep, .restart, .shutdown]) { action in
                            Button { powerConfirm = action } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: action.symbol).font(.body.weight(.semibold))
                                    Text(action.title).font(.footnote.weight(.medium))
                                        .lineLimit(1).minimumScaleFactor(0.8)
                                }
                                .frame(maxWidth: .infinity, minHeight: 50)
                            }
                            .buttonStyle(.bordered)
                            .tint(action == .sleep ? .indigo : .red)
                            .disabled(busy)
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10))
                } header: {
                    Text("Power")
                } footer: {
                    Text("Keep awake stops idle sleep so the remote stays reachable. Wake display turns the screen back on, but does not bypass the Mac's local unlock requirement.")
                }

                alertsSection.id("alerts")

                Section("View") {
                    Button { showRemoteDesktop = true } label: {
                        Label("Control Mac live", systemImage: "rectangle.inset.filled.and.person.filled")
                    }
                    Button { showCamera = true } label: {
                        Label("View webcam", systemImage: "web.camera.fill")
                    }
                    Button { showScreenshot = true } label: {
                        Label("Take screenshot", systemImage: "camera.viewfinder")
                    }
                }

                sendSection.id("send")

                Section("Automation") {
                    NavigationLink {
                        ShortcutsView()
                    } label: {
                        Label("Run a Mac Shortcut", systemImage: "square.2.layers.3d.fill")
                    }
                }

                Section("Widget") {
                    NavigationLink {
                        WidgetButtonsView()
                    } label: {
                        Label("Choose widget buttons", systemImage: "square.grid.2x2.fill")
                    }
                }
                .id("widget")

                if let status, !status.missingPermissions.isEmpty {
                    permissionsSection(status.missingPermissions)
                }

                Section("Connection") {
                    LabeledContent("Mac", value: selectedProfile.name)
                    LabeledContent("Tailscale IP", value: selectedProfile.host)
                    if let error = snapshot.error {
                        Label(error, systemImage: "wifi.slash").foregroundStyle(.orange)
                    }
                }
            }
            #if targetEnvironment(simulator)
            // Screenshot helper: MACREMOTE_SCROLL=<section id> jumps there on launch.
            .task {
                if ProcessInfo.processInfo.environment["MACREMOTE_OPEN"] == "alerts" { alertsSheet = AlertsSheet() }
                guard let target = ProcessInfo.processInfo.environment["MACREMOTE_SCROLL"] else { return }
                try? await Task.sleep(for: .seconds(2.5))
                proxy.scrollTo(target, anchor: .top)
            }
            #endif
            }
            .overlay {
                if profiles.isEmpty {
                    WelcomeView { showAddComputer = true }
                }
            }
            .navigationTitle(profiles.isEmpty ? "" : "Mac Remote")
            .refreshable {
                async let others: Void = refreshOthers()
                snapshot = await MacRemote.refresh(for: selectedProfile)
                await others
            }
            .task(id: selectedProfileID) {
                let profile = selectedProfile
                let refreshed = await MacRemote.refresh(for: profile)
                guard !Task.isCancelled, selectedProfileID == profile.id else { return }
                snapshot = refreshed
            }
            .onChange(of: selectedProfileID) { previousID, profileID in
                guard let profile = profiles.first(where: { $0.id == profileID }) else { return }
                otherSnapshots[previousID] = snapshot
                MacRemote.select(profile)
                snapshot = MacRemote.snapshot(for: profile)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task { await PushRegistration.uploadSaved() }
                    Task {
                        let profile = selectedProfile
                        let refreshed = await MacRemote.refresh(for: profile)
                        guard !Task.isCancelled, selectedProfileID == profile.id else { return }
                        snapshot = refreshed
                    }
                }
            }
            // Keeps the other cards' online state current while the app is open.
            .task(id: OthersPoll(ids: profiles.map(\.id), selectedID: selectedProfileID, active: scenePhase == .active)) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    await refreshOthers()
                    try? await Task.sleep(for: .seconds(60))
                }
            }
            .sheet(isPresented: $showAddComputer) {
                AddComputerView { profile in
                    profiles = ComputerStore.profiles
                    selectedProfileID = profile.id
                    show("Added \(profile.name)")
                    Task { await PushRegistration.uploadSaved() }
                }
            }
            .alert("Rename computer", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { profile in
                TextField("Name", text: $newName)
                Button("Save") { rename(profile) }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog(removing.map { "Remove \($0.name)?" } ?? "",
                                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible, presenting: removing) { profile in
                Button("Remove", role: .destructive) { remove(profile) }
            } message: { _ in
                Text("This only removes it from this iPhone. The Mac keeps running its agent, and you can add it again.")
            }
            // Restarts whenever the Mac, foreground state or full-screen views change, so the loop
            // never runs on a stale copy of those values.
            .task(id: NowPlayingPoll(profileID: selectedProfileID, active: scenePhase == .active,
                                     paused: showRemoteDesktop || showCamera)) {
                guard scenePhase == .active, !showRemoteDesktop, !showCamera, !profiles.isEmpty else { return }
                while !Task.isCancelled {
                    await loadNowPlaying()
                    try? await Task.sleep(for: .seconds(3))
                }
            }
            .onChange(of: selectedProfileID) { _, _ in nowPlaying = nil }
            .confirmationDialog(
                powerConfirm.map { "\($0.title) \(selectedProfile.name)?" } ?? "",
                isPresented: Binding(get: { powerConfirm != nil }, set: { if !$0 { powerConfirm = nil } }),
                titleVisibility: .visible,
                presenting: powerConfirm
            ) { action in
                Button(action.title, role: action == .sleep ? nil : .destructive) { runPower(action) }
                Button("Cancel", role: .cancel) {}
            } message: { action in
                Text(action.warning)
            }
            .sheet(item: $alertsSheet) { sheet in AlertHistoryView(focusID: sheet.focusID) }
            .onReceive(router.$eventID) { eventID in
                guard let eventID else { return }
                router.eventID = nil
                alertsSheet = AlertsSheet(focusID: eventID)
            }
            .sheet(isPresented: $showCamera) { CameraView() }
            .sheet(isPresented: $showScreenshot) { ScreenshotView() }
            .fullScreenCover(isPresented: $showRemoteDesktop) { RemoteDesktopView() }
            #if targetEnvironment(simulator)
            .onAppear { if ProcessInfo.processInfo.environment["MACREMOTE_OPEN_LIVE"] != nil { showRemoteDesktop = true } }
            #endif
            .overlay(alignment: .bottom) { toastView }
            .animation(.snappy, value: toast)
        }
    }

    // MARK: Sections

    private var brightnessSection: some View {
        Section {
            if let brightness = status?.brightness {
                HStack(spacing: 12) {
                    Button { perform(.brightnessDown) } label: {
                        Image(systemName: "sun.min.fill").font(.subheadline).frame(width: 28, height: 28)
                    }
                    .buttonStyle(.borderless)
                    .disabled(busy)
                    .accessibilityLabel("Brightness down")

                    Slider(
                        value: Binding(
                            get: { brightnessDraft ?? Double(brightness) },
                            set: { brightnessDraft = $0 }),
                        in: 0...100,
                        onEditingChanged: { editing in
                            guard !editing, let level = brightnessDraft else { return }
                            setBrightness(Int(level.rounded()))
                        })
                    .accessibilityLabel("Mac brightness")
                    .accessibilityValue("\(Int((brightnessDraft ?? Double(brightness)).rounded())) percent")

                    Button { perform(.brightnessUp) } label: {
                        Image(systemName: "sun.max.fill").font(.title3).frame(width: 28, height: 28)
                    }
                    .buttonStyle(.borderless)
                    .disabled(busy)
                    .accessibilityLabel("Brightness up")

                    Text("\(Int((brightnessDraft ?? Double(brightness)).rounded()))%")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 42, alignment: .trailing)
                }
                .listRowSeparator(.hidden)
            } else {
                Label(status == nil ? "Brightness unknown" : "This Mac doesn't report brightness",
                      systemImage: "sun.max")
                    .foregroundStyle(.secondary)
            }
            if status?.brightness != nil || isWatching {
                let guarding = isWatching
                Button { if guarding { stopWatching() } else { dimAndWatch() } } label: {
                    Label(guarding ? "Stop" : "Go dark & watch",
                          systemImage: guarding ? "stop.fill" : "moon.fill")
                        .symbolRenderingMode(.monochrome)
                        .foregroundStyle(.white)
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .listRowSeparator(.hidden)
                .tint(guarding ? .red : .indigo)
                .disabled(busy)
                .listRowInsets(EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10))
                .accessibilityHint(guarding ? "Stops watching and brings the Mac's screens back if they're dark"
                                            : "Sets the Mac's brightness to 0 and alerts you if someone changes it")
                if guarding {
                    Label((status?.brightness ?? 0) < 2 ? "Dark and watching" : "Watching", systemImage: "checkmark.shield.fill")
                        .font(.subheadline)
                        .foregroundStyle(.green)
                }

                Toggle(isOn: Binding(
                    get: { status?.brightnessWatch?.armed ?? false },
                    set: { setWatch(on: $0) })
                ) {
                    Label("Notify me if it changes", systemImage: "bell.badge.fill")
                }
                .disabled(busy)
                if let watch = status?.brightnessWatch, watch.armed {
                    Toggle(isOn: Binding(
                        get: { watch.attachPhoto },
                        set: { attach in
                            Task {
                                snapshot = await MacRemote.setBrightnessWatch(attachPhoto: attach)
                                if let error = snapshot.error ?? snapshot.actionError { show(error) }
                            }
                        })
                    ) {
                        Label("Include webcam photo", systemImage: "web.camera")
                    }
                    Toggle(isOn: Binding(
                        get: { watch.lockOnChange ?? false },
                        set: { lock in
                            Task {
                                snapshot = await MacRemote.setBrightnessWatch(lockOnChange: lock)
                                if let error = snapshot.error ?? snapshot.actionError { show(error) }
                            }
                        })
                    ) {
                        Label("Lock the Mac when it changes", systemImage: "lock.fill")
                    }
                    if let since = watch.since {
                        Text("Watching from \(watch.baseline)% since \(since.formatted(date: .omitted, time: .shortened))")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Button { alertsSheet = AlertsSheet() } label: {
                    HStack {
                        Label("Alerts & photos", systemImage: "photo.on.rectangle.angled")
                        Spacer()
                        if let count = status?.brightnessWatch?.alertCount, count > 0 {
                            Text("\(count)").foregroundStyle(.secondary)
                        }
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                }
                .foregroundStyle(.primary)
                if let alert = status?.brightnessWatch?.lastAlert {
                    Label("Last change \(alert.from)% → \(alert.to)% at \(alert.at.formatted(date: .abbreviated, time: .shortened))",
                          systemImage: "exclamationmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
        } header: {
            Text("Brightness")
        } footer: {
            if status?.brightnessWatch?.armed == true {
                Text("You get a notification when someone at the Mac changes the brightness (keys, Control Center or Settings). With Lock on, the Mac locks the moment it changes; the webcam photo is still taken. Changes you make here don't count, and automatic adjustments are ignored unless someone is using the Mac. At most one alert a minute. Stop, or unlocking the Mac in person, ends the watch.")
            }
        }
    }

    private var alertsSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { status?.batteryAlerts ?? true },
                set: { perform($0 ? .batteryAlertsOn : .batteryAlertsOff) })
            ) {
                Label("Battery alerts", systemImage: "battery.25percent")
            }
            .disabled(busy || status == nil)
            Button {
                attempt {
                    try await MacRemote.sendTestAlert()
                    return "Test alert sent"
                }
            } label: {
                Label("Send a test alert", systemImage: "bell.fill")
            }
            .disabled(busy)
            if status?.phoneAlerts == false {
                Label("This phone isn't registered for alerts yet. Allow notifications for Mac Remote in Settings, then reopen the app.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("Phone alerts")
        } footer: {
            Text("Battery alerts fire at 20% and 10% when the Mac is unplugged, and when it finishes charging. Alerts come straight from the Mac to this app as notifications.")
        }
    }

    private func setWatch(on: Bool) {
        Task {
            busy = true
            snapshot = await MacRemote.setBrightnessWatch(on: on)
            busy = false
            if let error = snapshot.error ?? snapshot.actionError {
                show(error)
            } else if on {
                show("Watching brightness at \(snapshot.status?.brightnessWatch?.baseline ?? 0)%")
            }
        }
    }

    /// One tap: brightness to 0%, then watch for anyone changing it.
    private func dimAndWatch() {
        Task {
            busy = true
            snapshot = await MacRemote.setBrightnessWatch(on: true, level: 0)
            busy = false
            if let error = snapshot.error ?? snapshot.actionError {
                show(error)
            } else {
                show(status?.brightnessWatch?.lockOnChange == true
                     ? "Screen dark. Watching, and will lock on change."
                     : "Screen dark. You'll be alerted if it changes.")
            }
        }
    }

    /// Also true once someone has turned the brightness up: the watch goes on until it's stopped.
    private var isWatching: Bool { status?.brightnessWatch?.armed == true }

    /// Ends both halves of "Go dark & watch".
    private func stopWatching() {
        Task {
            busy = true
            snapshot = await MacRemote.setBrightnessWatch(on: false, restore: true)
            busy = false
            show(snapshot.error ?? snapshot.actionError ?? "Stopped watching.")
        }
    }

    // MARK: Computers

    private func refreshOthers() async {
        await withTaskGroup(of: (String, MacSnapshot).self) { group in
            for profile in profiles where profile.id != selectedProfileID {
                group.addTask { (profile.id, await MacRemote.refresh(for: profile)) }
            }
            for await (id, snapshot) in group { otherSnapshots[id] = snapshot }
        }
    }

    private func rename(_ profile: MacRemoteProfile) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            try ComputerStore.rename(profile, to: String(name.prefix(40)))
            profiles = ComputerStore.profiles
        } catch { show(MacRemote.describe(error)) }
    }

    private func remove(_ profile: MacRemoteProfile) {
        do {
            try ComputerStore.remove(profile)
            profiles = ComputerStore.profiles
            otherSnapshots[profile.id] = nil
            if !profiles.contains(where: { $0.id == selectedProfileID }) { selectedProfileID = profiles.first?.id ?? MacRemoteProfile.none.id }
        } catch { show(MacRemote.describe(error)) }
    }

    private func loadNowPlaying() async {
        guard let info = try? await MacRemote.nowPlaying(), !Task.isCancelled else { return }
        nowPlaying = info
        nowPlayingFetchedAt = Date()
    }

    private func runPower(_ action: PowerAction) {
        attempt {
            try await MacRemote.power(action)
            switch action {
            case .sleep: return "Mac is going to sleep"
            case .restart: return "Mac is restarting"
            case .shutdown: return "Mac is shutting down"
            }
        }
    }

    private func setBrightness(_ level: Int) {
        Task {
            busy = true
            snapshot = await MacRemote.setBrightness(level)
            brightnessDraft = nil
            busy = false
            if let error = snapshot.error ?? snapshot.actionError { show(error) }
        }
    }

    private var sendSection: some View {
        Section {
            HStack(alignment: .firstTextBaseline) {
                TextField("Text or link", text: $sendText, axis: .vertical)
                    .lineLimit(1...4)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                PasteButton(payloadType: String.self) { strings in
                    Task { @MainActor in sendText = strings.first ?? "" }
                }
                .labelStyle(.iconOnly)
                .buttonBorderShape(.circle)
                .controlSize(.small)
            }
            HStack(spacing: 8) {
                smallButton("Copy", "doc.on.clipboard", disabled: sendText.isEmpty) {
                    try await MacRemote.setClipboard(sendText)
                    return "Copied to Mac clipboard"
                }
                smallButton("Open", "safari", disabled: webURL == nil) {
                    try await MacRemote.open(webURL!)
                    return "Opened on Mac"
                }
                smallButton("Say", "waveform", disabled: sendText.isEmpty) {
                    try await MacRemote.say(sendText)
                    return "Speaking on Mac"
                }
            }
            Button {
                attempt {
                    let text = try await MacRemote.clipboard()
                    MacRemote.setLocalClipboard(text)
                    return text.isEmpty ? "Mac clipboard is empty" : "Copied Mac clipboard to iPhone"
                }
            } label: {
                Label("Get Mac clipboard", systemImage: "arrow.down.doc")
            }
        } header: {
            Text("Send to Mac")
        } footer: {
            Text("Tip: in the Shortcuts app, “Copy to Mac Clipboard” and “Open Link on Mac” can go in the share sheet.")
        }
    }

    private func permissionsSection(_ missing: [String]) -> some View {
        Section {
            ForEach(missing, id: \.self) { item in
                Label(item, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            Button {
                perform(.requestPermissions, success: "Check your Mac for permission prompts")
            } label: {
                Label("Ask on the Mac", systemImage: "hand.raised.fill")
            }
        } header: {
            Text("Mac permissions needed")
        } footer: {
            Text("macOS asks on the Mac itself. Turn on “macremoted” under System Settings → Privacy & Security for each item.")
        }
    }

    @ViewBuilder
    private var toastView: some View {
        if let toast {
            Text(toast)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.thinMaterial, in: Capsule())
                .padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    // MARK: Helpers

    private var webURL: URL? {
        let trimmed = sendText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host() != nil
        else { return nil }
        return url
    }

    private func show(_ message: String) {
        toast = message
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            if toast == message { toast = nil }
        }
    }

    private func perform(_ action: MacAction, success: String? = nil) {
        Task {
            busy = true
            snapshot = await MacRemote.perform(action)
            busy = false
            if let error = snapshot.error ?? snapshot.actionError {
                show(error)
            } else if let success {
                show(success)
            }
        }
    }

    private func attempt(_ work: @escaping () async throws -> String) {
        Task {
            busy = true
            defer { busy = false }
            do { show(try await work()) } catch { show(error.localizedDescription) }
        }
    }

    @ViewBuilder
    private func actionButton(_ title: String, _ symbol: String, _ action: MacAction, tint: Color,
                              prominent: Bool = true) -> some View {
        let button = Button { perform(action) } label: {
            Label(title, systemImage: symbol)
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .tint(tint)
        .disabled(busy)
        if prominent {
            button.buttonStyle(.borderedProminent).foregroundStyle(.white)
        } else {
            button.buttonStyle(.bordered).foregroundStyle(tint == .secondary ? Color.primary : tint)
        }
    }

    private func mediaButton(_ symbol: String, _ action: MacAction) -> some View {
        Button {
            perform(action)
            Task {
                try? await Task.sleep(for: .milliseconds(700))
                await loadNowPlaying()
            }
        } label: {
            Image(systemName: symbol)
                .font(.title3)
                .frame(maxWidth: .infinity, minHeight: 40)
        }
        .buttonStyle(.bordered)
        .disabled(busy)
    }

    private func smallButton(_ title: String, _ symbol: String, disabled: Bool,
                             _ work: @escaping () async throws -> String) -> some View {
        Button { attempt(work) } label: {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.body.weight(.semibold))
                Text(title).font(.footnote.weight(.medium)).lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 46)
        }
        .buttonStyle(.bordered)
        .disabled(disabled || busy)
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

struct StatusCard: View {
    let profile: MacRemoteProfile
    let snapshot: MacSnapshot

    var body: some View {
        let status = snapshot.status
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(profile.name, systemImage: ComputerPicker.symbol(profile, status)).font(.headline)
                Spacer()
                if status?.keepAwake == true {
                    Image(systemName: "cup.and.saucer.fill").foregroundStyle(.brown)
                }
                if status?.cameraActive == true {
                    Image(systemName: "web.camera.fill").foregroundStyle(.green)
                }
                if status?.locked == true {
                    Label("Locked", systemImage: "lock.fill").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let battery = status?.battery {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: battery.symbolName)
                        .foregroundStyle(battery.isLow ? .red : battery.onAC ? .green : .primary)
                    Text("\(battery.percent)%").font(.system(.largeTitle, design: .rounded, weight: .semibold))
                }
                Text(battery.powerDescription).font(.subheadline).foregroundStyle(.secondary)
            }
            if let status {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 4) {
                    row(status.volumeSymbol, status.muted ? "Muted" : "Volume \(status.volumeDescription)")
                    if status.brightness != nil {
                        row(status.brightnessSymbol, "Brightness \(status.brightnessDescription)")
                    }
                    if let activity = status.activityDescription {
                        row(status.idleSeconds ?? 0 < 60 ? "person.fill" : "moon.zzz.fill", activity)
                    }
                    if let app = status.frontApp { row("macwindow", "\(app) in front") }
                    if let wifi = status.wifi { row("wifi", wifi) }
                    if let disk = status.diskDescription { row("internaldrive", disk) }
                }
                .font(.subheadline)
            }
            if let lastSync = snapshot.lastSync {
                Text("Synced \(Text(.currentDate, format: .reference(to: lastSync, allowedFields: [.second, .minute, .hour, .day], maxFieldCount: 1)))")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Not synced yet").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func row(_ symbol: String, _ text: String) -> some View {
        GridRow {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 22)
            Text(text).lineLimit(1)
        }
    }
}

struct NowPlayingCard: View {
    let info: NowPlayingDetail
    let fetchedAt: Date

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let data = info.artworkData, let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "music.note")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.quaternary)
                }
            }
            .frame(width: 60, height: 60)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 3) {
                Text(info.title ?? "").font(.headline).lineLimit(1)
                if let artist = info.artist {
                    Text(artist).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack(spacing: 4) {
                    Image(systemName: info.playing == true ? "play.fill" : "pause.fill")
                    Text(info.playing == true ? (info.app ?? "Playing") : "Paused\(info.app.map { " · \($0)" } ?? "")")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let duration = info.duration, duration > 0 {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let running = info.playing == true ? context.date.timeIntervalSince(fetchedAt) : 0
                        ProgressView(value: min(duration, max(0, (info.elapsed ?? 0) + running)), total: duration)
                            .tint(.secondary)
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}
