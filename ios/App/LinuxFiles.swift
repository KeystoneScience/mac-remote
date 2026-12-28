import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// Each folder keeps the profile it was opened with, even if the selected computer changes.
struct LinuxFilesView: View {
    let profile: MacRemoteProfile
    var body: some View {
        LinuxFolder(profile: profile, path: [])
    }
}

private struct LinuxFolder: View {
    let profile: MacRemoteProfile
    let path: [String]
    @State private var listing: Listing?
    @State private var busy: String?
    @State private var error: String?
    @State private var search = ""
    @State private var importing = false
    @State private var creating = false
    @State private var folderName = ""
    @State private var preview: URL?
    @State private var export: Download?

    private struct Listing: Decodable {
        let entries: [Entry]
        let truncated: Bool
    }

    private struct Entry: Decodable, Identifiable {
        let name: String
        let directory: Bool
        let size: Int64
        let modified: TimeInterval
        var id: Data { Data(name.utf8) }
        var details: String {
            let date = Date(timeIntervalSince1970: modified).formatted(date: .abbreviated, time: .shortened)
            if directory { return date }
            let bytes = ByteCountFormatter.string(fromByteCount: size, countStyle: .binary)
            return "\(bytes) · \(date)"
        }
    }

    private struct Download: Identifiable {
        let url: URL
        var id: URL { url }
    }

    private var entries: [Entry] {
        (listing?.entries ?? []).filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        List {
            Section {
                if let busy {
                    HStack {
                        ProgressView()
                        Text(busy).lineLimit(1).truncationMode(.middle)
                    }
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    if listing == nil { Button("Try Again") { Task { await load() } } }
                }
                if listing != nil && entries.isEmpty {
                    if search.isEmpty {
                        ContentUnavailableView("Empty Folder", systemImage: "folder",
                            description: Text("Upload a file from your iPhone or add one on \(profile.name)."))
                    } else {
                        ContentUnavailableView.search(text: search)
                    }
                }
                ForEach(entries) { entry in
                    if entry.directory {
                        NavigationLink {
                            LinuxFolder(profile: profile, path: path + [entry.name])
                        } label: { row(entry) }
                        .disabled(busy != nil)
                    } else {
                        fileRow(entry).disabled(busy != nil)
                    }
                }
            } header: {
                Text("MacRemote Files" + path.map { " / " + $0 }.joined()).textCase(nil)
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if listing?.truncated == true { Text("Showing the first 500 items. Move files into subfolders to see more.") }
                    Text("Only files in ~/MacRemote Files on \(profile.name) are shared. Transfers are limited to 8 MiB each.")
                }
            }
        }
        .readableWidth()
        .navigationTitle(path.last ?? "Files")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "Search this folder")
        .task { await load() }
        .refreshable { await load() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Upload File", systemImage: "arrow.up.doc") { importing = true }
                    Button("New Folder", systemImage: "folder.badge.plus") { folderName = ""; creating = true }
                } label: {
                    Label("Add to Folder", systemImage: "plus")
                }
                .disabled(busy != nil)
            }
        }
        .alert("New Folder", isPresented: $creating) {
            TextField("Folder name", text: $folderName)
            Button("Create") { createFolder() }.disabled(folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): upload(url)
            case .failure(let failure): error = failure.localizedDescription
            }
        }
        .quickLookPreview($preview)
        .sheet(item: $export) { download in
            SaveToFiles(url: download.url).ignoresSafeArea()
        }
        .onChange(of: preview) { old, _ in Self.removeTemporaryCopy(old) }
        .onChange(of: export?.url) { old, _ in Self.removeTemporaryCopy(old) }
    }

    private func row(_ entry: Entry) -> some View {
        HStack(spacing: 12) {
            Image(systemName: entry.directory ? "folder.fill" : "doc")
                .font(.title3).frame(width: 26).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name).foregroundStyle(.primary).lineLimit(2).truncationMode(.middle)
                Text(entry.details).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func fileRow(_ entry: Entry) -> some View {
        HStack {
            Button { download(entry, save: false) } label: {
                row(entry).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button { download(entry, save: true) } label: {
                Image(systemName: "arrow.down.circle").frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Save \(entry.name) to Files")
        }
    }

    private func request(_ action: String, _ fields: [String: Any] = [:]) async throws -> Data {
        var body = fields
        body["path"] = path
        return try await MacRemote.fetch("linux/files/" + action, method: "POST", json: body, timeout: 45, profile: profile)
    }

    private func refreshListing() async throws {
        let data = try await request("list")
        listing = try JSONDecoder().decode(Listing.self, from: data)
    }

    private func perform(_ message: String, _ operation: () async throws -> Void) async {
        guard busy == nil else { return }
        busy = message
        error = nil
        defer { busy = nil }
        do { try await operation() }
        catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    private func load() async {
        await perform("Loading…") { try await refreshListing() }
    }

    private func createFolder() {
        let name = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            await perform("Creating \(name)…") {
                _ = try await request("mkdir", ["name": name])
                search = ""
                try await refreshListing()
            }
        }
    }

    private func upload(_ url: URL) {
        Task {
            await perform("Uploading \(url.lastPathComponent)…") {
                let encoded = try await Self.readUpload(url)
                _ = try await request("upload", ["name": url.lastPathComponent, "data": encoded])
                search = ""
                try await refreshListing()
            }
        }
    }

    private func download(_ entry: Entry, save: Bool) {
        Task {
            await perform("Downloading \(entry.name)…") {
                guard entry.size <= Self.limit else { throw MacRemoteError.message("Files must be 8 MiB or smaller.") }
                let response = try await request("download", ["name": entry.name])
                let url = try await Self.writeDownload(response, name: entry.name)
                if save { export = Download(url: url) } else { preview = url }
            }
        }
    }

    nonisolated private static let limit = 8 * 1024 * 1024

    nonisolated private static func readUpload(_ url: URL) async throws -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        while let chunk = try file.read(upToCount: limit + 1 - data.count), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= limit else { throw MacRemoteError.message("Files must be 8 MiB or smaller.") }
        }
        // URL-safe Base64 avoids escaped slashes increasing the JSON request beyond its size limit.
        return data.base64EncodedString().replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
    }

    nonisolated private static func writeDownload(_ response: Data, name: String) async throws -> URL {
        struct Payload: Decodable { let data: Data }
        let bytes = try JSONDecoder().decode(Payload.self, from: response).data
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains("\\"),
              !name.contains("\0"), bytes.count <= limit else { throw MacRemoteError.message("Invalid file.") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = directory.appendingPathComponent(name, isDirectory: false)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            try bytes.write(to: url, options: [.withoutOverwriting, .completeFileProtection])
            return url
        } catch {
            removeTemporaryCopy(url)
            throw error
        }
    }

    nonisolated private static func removeTemporaryCopy(_ url: URL?) {
        guard let directory = url?.deletingLastPathComponent(),
              UUID(uuidString: directory.lastPathComponent) != nil,
              directory.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL
        else { return }
        try? FileManager.default.removeItem(at: directory)
    }
}

private struct SaveToFiles: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}
