import SwiftUI

/// Open the paired host's SSH shell or run a saved set of checks.
/// Saved actions send only predefined report IDs to the selected computer.
struct LinuxTerminalView: View {
    let profile: MacRemoteProfile
    @AppStorage private var saved: Data
    @State private var connection: TerminalConnection?
    @State private var catalog: LinuxCheckCatalog?
    @State private var loading = true
    @State private var error: String?
    @State private var showSSHSettings = false
    @State private var editing: LinuxQuickAction?
    @State private var running: UUID?
    @State private var result: LinuxReport?

    init(profile: MacRemoteProfile) {
        self.profile = profile
        _saved = AppStorage(wrappedValue: Data(), "linux.terminal.v1.\(profile.id).\(profile.host)")
    }

    private var preferences: LinuxTerminalPreferences {
        (try? JSONDecoder().decode(LinuxTerminalPreferences.self, from: saved)) ?? .init()
    }

    private var login: LinuxSSHLogin {
        if let catalog, catalog.keyOnly == true { return LinuxSSHLogin(user: catalog.user, port: catalog.port) }
        return preferences.login ?? LinuxSSHLogin(user: catalog?.user ?? "", port: catalog?.port ?? 22)
    }

    var body: some View {
        List {
            if let catalog, login.valid {
                SSHLoginSection(profile: profile, username: login.user, port: login.port,
                                hostKeys: catalog.hostKeys ?? [], keyOnly: catalog.keyOnly == true, connection: $connection) { showSSHSettings = true }
            } else if catalog != nil {
                Button("SSH Settings", systemImage: "slider.horizontal.3") { showSSHSettings = true }
            }
            if let error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Button("Try Again") { Task { await load() } }
                }
            }

            Section {
                if loading && catalog == nil { ProgressView("Loading checks…") }
                if let catalog {
                    ForEach(preferences.actions) { action in
                        actionRow(action, catalog: catalog)
                    }
                    Button("New Action", systemImage: "plus") {
                        editing = LinuxQuickAction(name: "", steps: [])
                    }
                }
            } header: {
                Text("Quick Actions")
            } footer: {
                Text("Tap to run a set of read-only checks. Hold an action to edit or remove it.")
            }
        }
        .readableWidth()
        .navigationTitle("Terminal")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: profile.id) { await load() }
        .refreshable { await load() }
        .fullScreenCover(item: $connection) { current in
            TerminalScreen(connection: current)
        }
        .sheet(isPresented: $showSSHSettings) {
            LinuxSSHSettings(login: login) { account in
                update { $0.login = account }
            }
        }
        .sheet(item: $editing) { action in
            if let catalog {
                LinuxActionEditor(action: action, catalog: catalog) { item in
                    update {
                        if let index = $0.actions.firstIndex(where: { $0.id == item.id }) {
                            $0.actions[index] = item
                        } else {
                            $0.actions.append(item)
                        }
                    }
                }
            }
        }
        .sheet(item: $result) { report in
            LinuxReportView(report: report)
        }
    }

    private func actionRow(_ action: LinuxQuickAction, catalog: LinuxCheckCatalog) -> some View {
        Button {
            run(action)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(action.name).foregroundStyle(.primary)
                    Text(action.steps.compactMap { id in catalog.checks.first { $0.id == id }?.name }
                        .joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if running == action.id { ProgressView() }
                else { Image(systemName: "play.fill").font(.subheadline) }
            }
            .contentShape(Rectangle())
        }
        .disabled(running != nil)
        .contextMenu {
            Button("Edit Action", systemImage: "pencil") { editing = action }
            Button("Remove Action", systemImage: "trash", role: .destructive) {
                update { $0.actions.removeAll { $0.id == action.id } }
            }
        }
    }

    private func update(_ change: (inout LinuxTerminalPreferences) -> Void) {
        var current = preferences
        change(&current)
        if let data = try? JSONEncoder().encode(current) { saved = data }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let data = try await MacRemote.fetch("linux/terminal/actions", profile: profile)
            catalog = try JSONDecoder().decode(LinuxCheckCatalog.self, from: data)
            error = nil
        } catch {
            if !Task.isCancelled { self.error = MacRemote.describe(error) }
        }
    }

    private func run(_ action: LinuxQuickAction) {
        guard running == nil else { return }
        running = action.id
        error = nil
        Task {
            defer { running = nil }
            do {
                let data = try await MacRemote.fetch("linux/terminal/run", method: "POST",
                    json: ["steps": action.steps], timeout: 15, profile: profile)
                let response = try JSONDecoder().decode(LinuxReport.Response.self, from: data)
                result = LinuxReport(title: action.name, results: response.results)
            } catch {
                self.error = MacRemote.describe(error)
            }
        }
    }
}

private struct LinuxCheckCatalog: Decodable {
    struct Check: Decodable, Identifiable {
        let id: String
        let name: String
    }
    let user: String
    let port: Int
    let hostKeys: [String]?
    let keyOnly: Bool?
    let maxSteps: Int
    let checks: [Check]
}

private struct LinuxQuickAction: Codable, Identifiable {
    var id = UUID()
    var name: String
    var steps: [String]
}

private struct LinuxTerminalPreferences: Codable {
    var login: LinuxSSHLogin?
    var actions = defaults
    private static let defaults = [
        LinuxQuickAction(name: "System Check", steps: ["uptime", "memory", "storage"]),
        LinuxQuickAction(name: "Top Processes", steps: ["cpu", "ram"]),
        LinuxQuickAction(name: "Failed Services", steps: ["failed", "userFailed"])
    ]
}

private struct LinuxSSHLogin: Codable {
    var user: String
    var port: Int

    var valid: Bool {
        user.range(of: #"^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,63}$"#, options: .regularExpression) != nil
            && (1...65535).contains(port)
    }

}

private struct LinuxSSHSettings: View {
    @Environment(\.dismiss) private var dismiss
    @State private var user: String
    @State private var port: String
    let save: (LinuxSSHLogin?) -> Void

    init(login: LinuxSSHLogin, save: @escaping (LinuxSSHLogin?) -> Void) {
        _user = State(initialValue: login.user)
        _port = State(initialValue: String(login.port))
        self.save = save
    }

    var body: some View {
        let edited = LinuxSSHLogin(user: user.trimmingCharacters(in: .whitespaces), port: Int(port) ?? 0)
        NavigationStack {
            Form {
                LabeledContent("Username") {
                    TextField("Username", text: $user).textInputAutocapitalization(.never)
                        .autocorrectionDisabled().multilineTextAlignment(.trailing)
                }
                LabeledContent("Port") {
                    TextField("22", text: $port).keyboardType(.numberPad).multilineTextAlignment(.trailing)
                }
                Button("Use Server Defaults") { save(nil); dismiss() }
            }
            .navigationTitle("SSH Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(edited); dismiss() }.disabled(!edited.valid)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct LinuxActionEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var action: LinuxQuickAction
    let catalog: LinuxCheckCatalog
    let save: (LinuxQuickAction) -> Void

    var body: some View {
        let name = action.name.trimmingCharacters(in: .whitespacesAndNewlines)
        NavigationStack {
            Form {
                Section { TextField("Action name", text: $action.name) }
                Section("Choose up to \(catalog.maxSteps) checks") {
                    ForEach(catalog.checks) { check in
                        let selected = action.steps.contains(check.id)
                        Button {
                            if selected { action.steps.removeAll { $0 == check.id } }
                            else { action.steps.append(check.id) }
                        } label: {
                            HStack {
                                Text(check.name).foregroundStyle(.primary)
                                Spacer()
                                if selected { Image(systemName: "checkmark") }
                            }
                        }
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .disabled(!selected && action.steps.count >= catalog.maxSteps)
                    }
                }
            }
            .navigationTitle(action.name.isEmpty ? "New Action" : "Quick Action")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { action.name = name; save(action); dismiss() }
                        .disabled(name.isEmpty || action.steps.isEmpty)
                }
            }
        }
    }
}

private struct LinuxReport: Identifiable {
    struct Response: Decodable { let results: [Row] }
    struct Row: Decodable {
        let title: String
        let output: String?
        let error: String?
    }
    let id = UUID()
    let title: String
    let results: [Row]
}

private struct LinuxReportView: View {
    @Environment(\.dismiss) private var dismiss
    let report: LinuxReport

    var body: some View {
        NavigationStack {
            List {
                ForEach(report.results, id: \.title) { row in
                    Section(row.title) {
                        if let error = row.error { Text(error).foregroundStyle(.orange) }
                        if let output = row.output {
                            ScrollView(.horizontal) {
                                Text(verbatim: output).font(.footnote.monospaced())
                                    .textSelection(.enabled).fixedSize()
                            }
                        }
                    }
                }
            }
            .navigationTitle(report.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
