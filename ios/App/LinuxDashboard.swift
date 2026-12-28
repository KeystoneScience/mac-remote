import SwiftUI

enum LinuxTool: String, CaseIterable, Identifiable {
    case terminal, files, services, processes, power, health
    var id: Self { self }

    var title: String {
        switch self {
        case .terminal: "Terminal"
        case .files: "Files"
        case .services: "Services"
        case .processes: "Processes"
        case .power: "Power"
        case .health: "System Health"
        }
    }

    var icon: String {
        switch self {
        case .terminal: "terminal"
        case .files: "folder.fill"
        case .services: "gearshape.2.fill"
        case .processes: "list.bullet.rectangle"
        case .power: "power"
        case .health: "waveform.path.ecg"
        }
    }
}

/// Keep the four shortcuts local to this server. The Mac widget keeps its own layout.
struct LinuxDashboard: View {
    let profile: MacRemoteProfile
    let open: (LinuxTool) -> Void
    @AppStorage private var saved: String
    @Environment(\.scenePhase) private var phase
    @State private var info: LinuxMetrics?
    @State private var error: String?
    @Environment(\.dynamicTypeSize) private var type

    init(profile: MacRemoteProfile, open: @escaping (LinuxTool) -> Void) {
        self.profile = profile
        self.open = open
        _saved = AppStorage(wrappedValue: "", "linux.tools.v1." + profile.id)
    }

    private var slots: [LinuxTool] {
        let chosen = saved.split(separator: ",").compactMap { LinuxTool(rawValue: String($0)) }
        return chosen.count == 4 && Set(chosen).count == 4 ? chosen : Array(LinuxTool.allCases.prefix(4))
    }

    var body: some View {
        Section {
            Button { open(.health) } label: {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("System Health", systemImage: LinuxTool.health.icon).font(.headline)
                        Spacer()
                        if let info, error == nil, let temp = info.temperature {
                            Text("\(Int(temp.rounded())) °C").foregroundStyle(.secondary).font(.subheadline)
                        }
                        Image(systemName: "chevron.right").foregroundStyle(.tertiary).font(.footnote.bold())
                    }
                    if error != nil {
                        Text("Metrics unavailable. Tap for details.").font(.subheadline).foregroundStyle(.secondary)
                    } else if let info {
                        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 16))
                        layout {
                            metric("CPU", info.cpu)
                            metric("RAM", info.ramPercent)
                            metric("Disk", info.diskPercent)
                        }
                    } else {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                }
                .padding(.vertical, 4).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                do {
                    info = try await LinuxMetrics.load(profile)
                    error = nil
                } catch {
                    if !Task.isCancelled { self.error = error.localizedDescription }
                }
                try? await Task.sleep(for: .seconds(4))
            }
        }
        Section {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: type.isAccessibilitySize ? 1 : 2), spacing: 10) {
                ForEach(slots.indices, id: \.self) { slot in
                    shortcut(slot)
                }
            }
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 10, trailing: 0))
            .listRowBackground(Color.clear)
            Menu {
                ForEach(LinuxTool.allCases) { item in
                    Button(item.title, systemImage: item.icon) { open(item) }
                }
            } label: {
                Label("All Linux Controls", systemImage: "ellipsis.circle")
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                    .padding(.horizontal, 16)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
            }
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        } footer: {
            Text("Hold a shortcut to change it for this computer.")
        }
    }

    private func metric(_ title: String, _ percent: Double?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            Text(percent.map { "\(Int($0.rounded()))%" } ?? "—")
                .font(.title3.weight(.semibold)).monospacedDigit()
            ProgressView(value: percent ?? 0, total: 100).tint(.accentColor)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func shortcut(_ slot: Int) -> some View {
        let item = slots[slot]
        return Menu {
            ForEach(LinuxTool.allCases) { option in
                Button(option.title, systemImage: item == option ? "checkmark" : option.icon) {
                    var next = slots
                    if let old = next.firstIndex(of: option) { next.swapAt(old, slot) }
                    else { next[slot] = option }
                    saved = next.map(\.rawValue).joined(separator: ",")
                }
            }
            if !saved.isEmpty { Button("Reset shortcuts", systemImage: "arrow.counterclockwise") { saved = "" } }
        } label: {
            VStack(spacing: 6) {
                Image(systemName: item.icon).font(.title3.weight(.medium)).foregroundStyle(.tint)
                Text(item.title).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity, minHeight: 70)
            .padding(.vertical, 3)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
        } primaryAction: {
            open(item)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title)
        .accessibilityHint("Hold to replace this shortcut")
    }
}

/// Authenticate before creating a management view or issuing its first request.
struct LinuxDestination: View {
    let tool: LinuxTool
    let profile: MacRemoteProfile
    @Environment(\.scenePhase) private var phase
    @State private var authorized = false
    @State private var pending = false
    @State private var failure: String?
    @State private var generation = 0

    var body: some View {
        Group {
            if tool == .health {
                LinuxHealthView(profile: profile)
            } else if authorized {
                switch tool {
                case .terminal: LinuxTerminalView(profile: profile)
                case .files: LinuxFilesView(profile: profile)
                case .services: LinuxServicesView(profile: profile)
                case .processes: LinuxProcessesView(profile: profile)
                case .power: LinuxPowerView(profile: profile)
                case .health: EmptyView()
                }
            } else {
                ContentUnavailableView {
                    Label(tool.title, systemImage: "lock.fill")
                } description: {
                    Text(failure ?? "Unlock to manage \(profile.name).")
                } actions: {
                    if pending { ProgressView() }
                    else { Button("Unlock") { Task { await unlock() } }.buttonStyle(.borderedProminent) }
                }
                .task { if failure == nil { await unlock() } }
            }
        }
        .onChange(of: phase) { _, state in
            if state == .background {
                generation += 1
                authorized = false
                failure = "Unlock to continue."
            }
        }
    }

    private func unlock() async {
        guard !pending else { return }
        let attempt = generation
        pending = true
        defer { pending = false }
        do {
            try await TinyComputerSecurity.authenticateForTinyComputer(reason: "Unlock \(tool.title) on \(profile.name).")
            if attempt == generation && phase != .background { authorized = true }
        } catch { failure = error.localizedDescription }
    }
}

private struct LinuxMetrics: Decodable {
    struct Network: Decodable {
        let name: String
        let received, sent: Int64
        let down, up: Int64?
    }
    let cpu, temperature, gpu: Double?
    let cores, uptime: Int
    let fans: [Int]
    let memory, available, disk, free: Int64
    let load: [Double]
    let network: [Network]

    var ramPercent: Double { 100 * Double(memory - available) / Double(max(1, memory)) }
    var diskPercent: Double { 100 * Double(disk - free) / Double(max(1, disk)) }

    static func load(_ profile: MacRemoteProfile) async throws -> Self {
        let data = try await MacRemote.fetch("linux/monitor/summary", profile: profile)
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

private func bytes(_ size: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
}

private struct LinuxHealthView: View {
    let profile: MacRemoteProfile
    @State private var metrics: LinuxMetrics?
    @State private var failure: String?
    @Environment(\.scenePhase) private var phase

    var body: some View {
        List {
            if let failure { Text(failure).foregroundStyle(.secondary) }
            if let metrics {
                Section(profile.name) {
                    LabeledContent("Uptime", value: Duration.seconds(metrics.uptime).formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated)))
                    LabeledContent("CPU cores", value: String(metrics.cores))
                    if let cpu = metrics.cpu { LabeledContent("CPU usage", value: "\(cpu)%") }
                    if let gpu = metrics.gpu { LabeledContent("GPU usage", value: "\(Int(gpu))%") }
                    if let temp = metrics.temperature { LabeledContent("CPU temperature", value: "\(temp) °C") }
                    ForEach(metrics.fans.indices, id: \.self) { i in
                        LabeledContent("Fan \(i + 1)", value: "\(metrics.fans[i]) RPM")
                    }
                    LabeledContent("Load (1, 5, 15 min)", value: metrics.load.map { String(format: "%.2f", $0) }.joined(separator: "  "))
                }
                Section("Capacity") {
                    LabeledContent("Memory used", value: "\(bytes(metrics.memory - metrics.available)) of \(bytes(metrics.memory))")
                    LabeledContent("Storage free", value: "\(bytes(metrics.free)) of \(bytes(metrics.disk))")
                }
                ForEach(metrics.network, id: \.name) { net in
                    Section(net.name) {
                        LabeledContent("Received", value: bytes(net.received))
                        LabeledContent("Sent", value: bytes(net.sent))
                        if let down = net.down, let up = net.up {
                            LabeledContent("Transfer rate", value: "↓ \(bytes(down))/s   ↑ \(bytes(up))/s")
                        }
                    }
                }
            } else if failure == nil { ProgressView() }
        }
        .navigationTitle("System Health").readableWidth()
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                do { metrics = try await LinuxMetrics.load(profile); failure = nil }
                catch { if !Task.isCancelled { failure = error.localizedDescription } }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

private struct LinuxProcessesView: View {
    struct Sample: Decodable {
        struct Process: Decodable {
            let name: String
            let pid: Int
            let cpu: Double
            let memory: Int64
        }
        let processes: [Process]
        let count: Int
    }
    let profile: MacRemoteProfile
    @State private var sample: Sample?
    @State private var failure: String?
    @State private var byMemory = false
    @State private var query = ""
    @Environment(\.scenePhase) private var phase

    private var rows: [Sample.Process] {
        let all = sample?.processes ?? []
        let sorted = byMemory ? all.sorted { $0.memory > $1.memory } : all
        return sorted.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || String($0.pid).contains(query) }
    }

    var body: some View {
        List {
            Picker("Sort by", selection: $byMemory) {
                Text("CPU").tag(false)
                Text("Memory").tag(true)
            }.pickerStyle(.segmented)
            if let failure { Text(failure).foregroundStyle(.secondary) }
            if let sample {
                Section {
                    ForEach(rows, id: \.pid) { row in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(row.name).lineLimit(1)
                                Text("PID \(String(row.pid))").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("\(row.cpu, specifier: "%.1f")%").foregroundStyle(byMemory ? .secondary : .primary)
                            Text(bytes(row.memory)).foregroundStyle(byMemory ? .primary : .secondary)
                        }.monospacedDigit().font(.subheadline)
                    }
                } header: { Text("\(rows.count) of \(sample.count) user processes") }
                footer: { Text("100% CPU represents one core. Memory is resident size. Showing up to 500 processes.") }
            } else if failure == nil { ProgressView() }
        }
        .readableWidth().navigationTitle("Processes").searchable(text: $query, prompt: "Name or PID")
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                do {
                    let data = try await MacRemote.fetch("linux/monitor/processes", profile: profile)
                    sample = try JSONDecoder().decode(Sample.self, from: data)
                    failure = nil
                } catch { if !Task.isCancelled { failure = error.localizedDescription } }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}
