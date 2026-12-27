import SwiftUI

/// Lists the Shortcuts on the Mac and runs one on tap.
struct ShortcutsView: View {
    @State private var names: [String] = []
    @State private var loading = true
    @State private var error: String?
    @State private var running: String?
    @State private var search = ""
    @State private var result: ShortcutResult?

    struct ShortcutResult: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    private var filtered: [String] {
        search.isEmpty ? names : names.filter { $0.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        List {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            ForEach(filtered, id: \.self) { name in
                Button { run(name) } label: {
                    HStack {
                        Label(name, systemImage: "square.2.layers.3d.fill")
                            .foregroundStyle(.primary)
                        Spacer()
                        if running == name { ProgressView() }
                    }
                }
                .disabled(running != nil)
            }
        }
        .overlay {
            if loading, names.isEmpty { ProgressView("Loading Shortcuts from Mac…") }
            else if !loading, names.isEmpty, error == nil {
                ContentUnavailableView("No Shortcuts", systemImage: "square.2.layers.3d",
                                       description: Text("Create Shortcuts in the Shortcuts app on your Mac."))
            }
        }
        .readableWidth()
        .navigationTitle("Mac Shortcuts")
        .searchable(text: $search)
        .refreshable { await load() }
        .task { await load() }
        .alert(item: $result) { result in
            Alert(title: Text(result.title), message: Text(result.message))
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            names = try await MacRemote.shortcuts()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func run(_ name: String) {
        running = name
        Task {
            defer { running = nil }
            do {
                let output = try await MacRemote.runShortcut(name)
                result = ShortcutResult(title: "Ran “\(name)”", message: output.isEmpty ? "Done." : output)
            } catch {
                result = ShortcutResult(title: "“\(name)” failed", message: error.localizedDescription)
            }
        }
    }
}
