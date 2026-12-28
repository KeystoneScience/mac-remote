import SwiftUI

private struct LinuxService: Decodable, Identifiable {
    enum Action: String, Decodable {
        case start, stop, restart
        var title: String { rawValue.capitalized }
    }

    let name: String
    let active: String
    let sub: String
    let managed: Bool
    let actions: [Action]
    let kind: String?
    let activation: String?
    let result: String?
    let triggers: [String]?

    var id: String { name }
    var title: String {
        switch name {
        case "t3code.service": "T3 Code"
        case "m4-video-queue.service": "M4 Video Queue"
        default: String(name.dropLast(".service".count))
        }
    }

    var state: String {
        switch (active, sub) {
        case ("active", "running"): "Running"
        case ("inactive", "dead"): "Inactive"
        case ("active", "exited"): "Active · Exited"
        default: active.capitalized
        }
    }

    var color: Color {
        switch active {
        case "active": .green
        case "failed": .red
        case "inactive": .secondary
        default: .orange
        }
    }
}

private struct ServiceChange: Identifiable {
    let service: LinuxService
    let action: LinuxService.Action
    let id = UUID()

    var warning: String {
        if action == .start {
            return service.kind == "oneshot" ? "This runs the job now." : "This starts the service now."
        }
        if service.name == "t3code.service" {
            return action == .stop ? "T3 Code will be unavailable until you start it again."
                                   : "Connected T3 Code sessions will disconnect."
        }
        return "This may interrupt work in progress."
    }
}

struct LinuxServicesView: View {
    let profile: MacRemoteProfile
    @State private var services: [LinuxService] = []
    @State private var search = ""
    @State private var loading = true
    @State private var change: ServiceChange?
    @State private var pending: String?
    @State private var error: String?
    @State private var notice: String?

    private struct Response: Decodable {
        let services: [LinuxService]
    }

    var body: some View {
        List {
            if let error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    Button("Refresh") { Task { await load() } }
                }
            } else if let notice {
                Label(notice, systemImage: "clock")
            }
            serviceSection("Manage", managed: true)
            serviceSection("Other user services", managed: false)
        }
        .readableWidth()
        .navigationTitle("Services")
        .searchable(text: $search, prompt: "Find a user service")
        .overlay {
            if loading && services.isEmpty {
                ProgressView("Checking \(profile.name)…")
            } else if error == nil && services.isEmpty {
                ContentUnavailableView("No user services", systemImage: "gearshape.2")
            } else if error == nil && !search.isEmpty && !services.contains(where: matches) {
                ContentUnavailableView.search(text: search)
            }
        }
        .refreshable { await load() }
        .task(id: profile.id) {
            await load()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled else { return }
                if pending == nil && change == nil { await load() }
            }
        }
        .alert(item: $change) { selection in
            let title = selection.action.title
            let confirm: Alert.Button = selection.action == .start
                ? .default(Text(title)) { submit(selection) }
                : .destructive(Text(title)) { submit(selection) }
            return Alert(title: Text("\(title) \(selection.service.title) on \(profile.name)?"),
                         message: Text(selection.warning), primaryButton: confirm, secondaryButton: .cancel())
        }
    }

    private func matches(_ service: LinuxService) -> Bool {
        search.isEmpty || service.name.localizedCaseInsensitiveContains(search)
            || service.title.localizedCaseInsensitiveContains(search)
    }

    @ViewBuilder
    private func serviceSection(_ title: String, managed: Bool) -> some View {
        let items = services.filter { $0.managed == managed && matches($0) }
        if !items.isEmpty {
            Section {
                ForEach(items) { service in
                    DisclosureGroup {
                        LabeledContent("Unit", value: service.name)
                        LabeledContent("State", value: "\(service.active) · \(service.sub)")
                        if let activation = service.activation {
                            LabeledContent("Startup", value: activation.capitalized)
                        }
                        if let result = service.result, !result.isEmpty {
                            LabeledContent("Result", value: result.capitalized)
                        }
                        if let triggers = service.triggers, !triggers.isEmpty {
                            LabeledContent("Triggered by", value: triggers.joined(separator: ", "))
                        }
                        ForEach(service.actions, id: \.self) { action in
                            Button(action.title, role: action == .start ? nil : .destructive) {
                                change = ServiceChange(service: service, action: action)
                            }
                            .disabled(pending != nil || error != nil || loading)
                        }
                    } label: {
                        HStack {
                            Circle().fill(service.color).frame(width: 8, height: 8)
                            Text(service.title)
                            Spacer()
                            if pending == service.id {
                                ProgressView()
                            } else {
                                Text(service.state).foregroundStyle(.secondary).font(.subheadline)
                            }
                        }
                    }
                }
            } header: {
                Text(title)
            } footer: {
                if !managed { Text("These services are read-only on \(profile.name).") }
            }
        }
    }

    private func load() async {
        defer { loading = false }
        do {
            let data = try await MacRemote.fetch("linux/services/list", profile: profile)
            guard !Task.isCancelled else { return }
            services = try JSONDecoder().decode(Response.self, from: data).services
            error = nil
            notice = nil
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func submit(_ selection: ServiceChange) {
        guard pending == nil else { return }
        pending = selection.service.id
        notice = nil
        Task {
            defer { pending = nil }
            do {
                let body: [String: Any] = ["name": selection.service.id, "action": selection.action.rawValue,
                                           "confirmed": true]
                _ = try await MacRemote.fetch("linux/services/action", method: "POST", json: body, profile: profile)
                try await Task.sleep(for: .seconds(1))
                await load()
                notice = "\(selection.action.title) requested for \(selection.service.title)."
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private enum LinuxPowerAction: String, CaseIterable, Identifiable {
    case suspend, restart, shutdown
    var id: Self { self }

    var title: String {
        switch self {
        case .suspend: "Suspend"
        case .restart: "Restart"
        case .shutdown: "Shut Down"
        }
    }

    var symbol: String {
        switch self {
        case .suspend: "moon.fill"
        case .restart: "arrow.clockwise"
        case .shutdown: "power"
        }
    }

    var warning: String {
        switch self {
        case .suspend: "Work will pause and the remote will disconnect. Someone may need to wake the computer in person."
        case .restart: "Running jobs will stop. Unsaved work may be lost. The remote will disconnect until the computer restarts."
        case .shutdown: "Running jobs will stop and unsaved work may be lost. You can’t turn the computer back on from this app."
        }
    }

    func availability(_ capability: String?) -> String {
        switch capability {
        case "yes": "Available"
        case "challenge": "Requires local authorization"
        case "no": "Denied by Linux"
        case "na": "Unsupported on this computer"
        default: "Couldn’t check permission"
        }
    }
}

struct LinuxPowerView: View {
    let profile: MacRemoteProfile
    @State private var capabilities: [String: String] = [:]
    @State private var selection: LinuxPowerAction?
    @State private var pending: LinuxPowerAction?
    @State private var loading = true
    @State private var message: String?

    private struct Response: Decodable {
        let capabilities: [String: String]
    }

    var body: some View {
        List {
            if let message {
                Label(message, systemImage: "info.circle")
                Button("Check again") { Task { await load() } }.disabled(loading)
            }
            Section {
                ForEach(LinuxPowerAction.allCases) { action in
                    let permission = capabilities[action.rawValue]
                    Button(role: .destructive) { selection = action } label: {
                        HStack {
                            Label {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(action.title)
                                    Text(action.availability(permission))
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: action.symbol)
                            }
                            Spacer()
                            if pending == action { ProgressView() }
                        }
                    }
                    .disabled(permission != "yes" || pending != nil || loading)
                }
            } header: {
                Text(profile.name)
            } footer: {
                Text("Only actions Linux allows without a local prompt can run from your phone.")
            }
        }
        .readableWidth()
        .navigationTitle("Power")
        .overlay { if loading { ProgressView() } }
        .task(id: profile.id) { await load() }
        .refreshable { await load() }
        .alert(item: $selection) { action in
            Alert(title: Text("\(action.title) \(profile.name)?"), message: Text(action.warning),
                  primaryButton: .destructive(Text(action.title)) { submit(action) },
                  secondaryButton: .cancel())
        }
    }

    private func load() async {
        guard pending == nil else { return }
        loading = true
        defer { loading = false }
        do {
            let data = try await MacRemote.fetch("linux/power/status", timeout: 10, profile: profile)
            capabilities = try JSONDecoder().decode(Response.self, from: data).capabilities
            message = nil
        } catch {
            capabilities = [:]
            message = error.localizedDescription
        }
    }

    private func submit(_ action: LinuxPowerAction) {
        guard capabilities[action.rawValue] == "yes", pending == nil else { return }
        pending = action
        Task {
            defer { pending = nil }
            do {
                _ = try await MacRemote.fetch("linux/power/action", method: "POST",
                                              json: ["action": action.rawValue, "confirmed": true], profile: profile)
                message = "Linux accepted the request. The remote may disconnect."
            } catch MacRemoteError.unreachable {
                message = "The connection closed. Check the computer’s state before trying again."
            } catch {
                message = error.localizedDescription
            }
            capabilities = [:]
        }
    }
}
