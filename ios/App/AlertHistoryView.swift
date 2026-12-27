import SwiftUI
import UIKit

/// Opens an alert's detail screen when a notification is tapped.
@MainActor
final class AlertRouter: ObservableObject {
    static let shared = AlertRouter()
    @Published var tapped: Alert?

    struct Alert: Equatable {
        var eventID: String
        /// Address of the Mac that sent it.
        var host: String?
    }
}

/// Brightness alerts the Mac recorded, with the webcam photo taken each time.
/// Photos stay on the Mac; this screen loads them over Tailscale.
struct AlertHistoryView: View {
    let profile: MacRemoteProfile
    /// Opens straight to this alert (from a tapped notification).
    var focusID: String?

    @State private var events: [AlertEvent] = []
    @State private var loading = true
    @State private var error: String?
    @State private var path: [AlertEvent] = []
    @State private var confirmClear = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if let error {
                    Label(error, systemImage: "wifi.slash").foregroundStyle(.orange)
                }
                ForEach(events) { event in
                    NavigationLink(value: event) { AlertRow(event: event, profile: profile) }
                }
                .onDelete { offsets in
                    let doomed = offsets.map { events[$0] }
                    events.remove(atOffsets: offsets)
                    Task {
                        do {
                            for event in doomed { try await MacRemote.clearAlerts(id: event.id, on: profile) }
                        } catch {
                            await load()  // bring back what's still on the Mac
                            self.error = MacRemote.describe(error)
                        }
                    }
                }
            }
            .navigationTitle(ComputerStore.profiles.count > 1 ? "Alerts from \(profile.name)" : "Alerts")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: AlertEvent.self) { AlertDetailView(event: $0, profile: profile) }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                if !events.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Delete All", role: .destructive) { confirmClear = true }
                    }
                }
            }
            .confirmationDialog("Delete all alerts and photos?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Delete All", role: .destructive) {
                    Task {
                        do {
                            try await MacRemote.clearAlerts(on: profile)
                            events = []
                        } catch {
                            self.error = MacRemote.describe(error)
                        }
                    }
                }
            } message: {
                Text("This deletes them from the Mac too.")
            }
            .overlay {
                if loading && events.isEmpty {
                    ProgressView()
                } else if events.isEmpty, error == nil {
                    ContentUnavailableView(
                        "No alerts yet",
                        systemImage: "sun.max.trianglebadge.exclamationmark",
                        description: Text("When someone at the Mac changes the brightness while you're watching it, the alert and webcam photo show up here."))
                }
            }
            .refreshable { await load() }
            .task { await load() }
        }
    }

    private func load() async {
        do {
            events = try await MacRemote.alertHistory(on: profile)
            error = nil
            if let focusID, path.isEmpty, let event = events.first(where: { $0.id == focusID }) {
                path = [event]
            }
        } catch {
            self.error = MacRemote.describe(error)
        }
        loading = false
    }
}

private struct AlertRow: View {
    let event: AlertEvent
    let profile: MacRemoteProfile

    var body: some View {
        HStack(spacing: 12) {
            AlertPhoto(event: event, profile: profile)
                .frame(width: 64, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 3) {
                Text("\(event.from)% → \(event.to)%").font(.headline)
                Text(event.at.formatted(date: .abbreviated, time: .shortened))
                    .font(.subheadline).foregroundStyle(.secondary)
                if event.lockedByWatch {
                    Label("Locked the Mac", systemImage: "lock.fill").font(.caption).foregroundStyle(.blue)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

struct AlertDetailView: View {
    let event: AlertEvent
    let profile: MacRemoteProfile
    @State private var image: UIImage?

    var body: some View {
        List {
            Section {
                if event.hasPhoto {
                    AlertPhoto(event: event, profile: profile, onLoad: { image = $0 })
                        .frame(maxWidth: .infinity)
                        .aspectRatio(4 / 3, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .listRowInsets(EdgeInsets())
                } else {
                    Label("No webcam photo for this alert", systemImage: "web.camera")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                LabeledContent("Brightness", value: "\(event.from)% → \(event.to)%")
                LabeledContent("When", value: event.at.formatted(date: .complete, time: .standard))
                if let app = event.frontApp { LabeledContent("Front app", value: app) }
                LabeledContent("Mac", value: event.lockedByWatch ? "Locked by Mac Remote"
                               : event.macWasLocked ? "Was already locked" : "Was unlocked")
            }
        }
        .navigationTitle(event.at.formatted(date: .abbreviated, time: .shortened))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let image {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: Image(uiImage: image),
                              preview: SharePreview("Mac webcam photo", image: Image(uiImage: image)))
                }
            }
        }
    }
}

/// Loads an alert's webcam photo from the Mac.
private struct AlertPhoto: View {
    let event: AlertEvent
    let profile: MacRemoteProfile
    var onLoad: ((UIImage) -> Void)?
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else if !event.hasPhoto || failed {
                Image(systemName: "web.camera").foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .clipped()
        .task(id: event.id) {
            guard event.hasPhoto, image == nil else { return }
            if let data = try? await MacRemote.alertPhoto(id: event.id, on: profile), let loaded = UIImage(data: data) {
                image = loaded
                onLoad?(loaded)
            } else {
                failed = true
            }
        }
    }
}
