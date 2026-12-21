import AppIntents
import SwiftUI
import WidgetKit

@main
struct MacRemoteWidgetBundle: WidgetBundle {
    var body: some Widget {
        MacRemoteWidget()
        LockMacControl()
        MacMuteControl()
        MacVolumeUpControl()
        MacVolumeDownControl()
        MacBrightnessUpControl()
        MacBrightnessDownControl()
        MacPlayPauseControl()
    }
}

/// Control ids are "<app bundle id>.<name>". Keep them stable: iOS drops added controls whose id changes.
private func controlKind(_ name: String) -> String {
    let widgetID = Bundle.main.bundleIdentifier ?? "macremote.widget"
    return (widgetID.hasSuffix(".widget") ? String(widgetID.dropLast(7)) : widgetID) + "." + name
}

// MARK: - Timeline

struct MacEntry: TimelineEntry {
    let date: Date
    let snapshot: MacSnapshot
}

struct MacProvider: TimelineProvider {
    func placeholder(in context: Context) -> MacEntry {
        MacEntry(date: .now, snapshot: .preview)
    }

    func getSnapshot(in context: Context, completion: @escaping (MacEntry) -> Void) {
        let cached = MacRemote.snapshot
        completion(MacEntry(date: .now, snapshot: context.isPreview && cached.status == nil ? .preview : cached))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<MacEntry>) -> Void) {
        Task {
            var snapshot = MacRemote.snapshot
            // A button intent just talked to the Mac; reuse that result instead of a second round trip.
            let recent = snapshot.lastAttempt.map { Date.now.timeIntervalSince($0) < 5 } ?? false
            if !recent { snapshot = await MacRemote.refresh() }
            let next = Date.now.addingTimeInterval(snapshot.isOnline ? 15 * 60 : 5 * 60)
            completion(Timeline(entries: [MacEntry(date: .now, snapshot: snapshot)], policy: .after(next)))
        }
    }
}

// MARK: - Widget

struct MacRemoteWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "MacRemoteWidget", provider: MacProvider()) { entry in
            MacWidgetView(snapshot: entry.snapshot)
                .containerBackground(for: .widget) {
                    LinearGradient(
                        colors: [Color(red: 0.13, green: 0.15, blue: 0.22), Color(red: 0.05, green: 0.06, blue: 0.09)],
                        startPoint: .topLeading, endPoint: .bottomTrailing)
                }
        }
        .configurationDisplayName("Mac Remote")
        .description("Your Mac's battery, with lock, mute and volume buttons.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular, .accessoryCircular])
    }
}

struct MacWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let snapshot: MacSnapshot

    var body: some View {
        switch family {
        case .systemSmall: SmallView(snapshot: snapshot).foregroundStyle(.white)
        case .systemMedium: MediumView(snapshot: snapshot).foregroundStyle(.white)
        case .accessoryCircular: CircularView(snapshot: snapshot)
        default: RectangularView(snapshot: snapshot)
        }
    }
}

// MARK: - Pieces

struct SyncLine: View {
    let snapshot: MacSnapshot

    var body: some View {
        HStack(spacing: 4) {
            if !snapshot.isOnline {
                Image(systemName: "wifi.slash").foregroundStyle(.orange)
            }
            if let lastSync = snapshot.lastSync {
                let ago = Text(.currentDate, format: .reference(
                    to: lastSync, allowedFields: [.second, .minute, .hour, .day], maxFieldCount: 1))
                Text(snapshot.isOnline ? "Synced \(ago)" : "Offline · \(ago)")
            } else {
                Text(snapshot.error == nil ? "Not synced yet" : "Offline")
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
    }
}

struct BatteryReadout: View {
    let battery: MacStatus.Battery?
    var size: CGFloat = 30

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: battery?.symbolName ?? "powerplug.fill")
                .font(.system(size: size * 0.55))
                .foregroundStyle(tint)
            Text(battery.map { "\($0.percent)%" } ?? "AC")
                .font(.system(size: size, weight: .semibold, design: .rounded))
                .contentTransition(.numericText())
        }
    }

    private var tint: Color {
        guard let battery else { return .secondary }
        if battery.isLow { return .red }
        return battery.onAC ? .green : .white
    }
}

struct ControlButton<I: AppIntent>: View {
    let intent: I
    let symbol: String
    var tint: Color = .white.opacity(0.14)

    var body: some View {
        Button(intent: intent) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(tint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// Lock, Mute, Volume −, Volume + in a 2×2 grid.
struct ControlGrid: View {
    let snapshot: MacSnapshot
    var spacing: CGFloat = 6

    var body: some View {
        let muted = snapshot.status?.muted == true
        Grid(horizontalSpacing: spacing, verticalSpacing: spacing) {
            GridRow {
                ControlButton(intent: LockMacIntent(), symbol: "lock.fill", tint: .blue.opacity(0.55))
                ControlButton(intent: MacMuteIntent(),
                              symbol: muted ? "speaker.slash.fill" : "speaker.fill",
                              tint: muted ? .orange.opacity(0.5) : .white.opacity(0.14))
            }
            GridRow {
                ControlButton(intent: MacVolumeDownIntent(), symbol: "speaker.minus.fill")
                ControlButton(intent: MacVolumeUpIntent(), symbol: "speaker.plus.fill")
            }
        }
    }
}

struct Header: View {
    let snapshot: MacSnapshot

    var body: some View {
        Button(intent: RefreshMacIntent()) {
            HStack(spacing: 5) {
                Image(systemName: "laptopcomputer")
                Text(snapshot.status?.name ?? "Mac")
                    .fontWeight(.semibold)
                    .lineLimit(1)
                if snapshot.status?.locked == true {
                    Image(systemName: "lock.fill").foregroundStyle(.secondary)
                }
            }
            .font(.caption)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Families

struct SmallView: View {
    let snapshot: MacSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Header(snapshot: snapshot)
            BatteryReadout(battery: snapshot.status?.battery, size: 24)
            SyncLine(snapshot: snapshot)
            Spacer(minLength: 6)
            ControlGrid(snapshot: snapshot)
                .frame(height: 76)
        }
    }
}

struct MediumView: View {
    let snapshot: MacSnapshot

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Header(snapshot: snapshot)
                Spacer(minLength: 0)
                BatteryReadout(battery: snapshot.status?.battery, size: 34)
                Text(snapshot.status?.battery?.powerDescription ?? "Desktop · on power")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                SyncLine(snapshot: snapshot)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ControlGrid(snapshot: snapshot, spacing: 8)
                .frame(width: 136)
        }
    }
}

struct RectangularView: View {
    let snapshot: MacSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Header(snapshot: snapshot).font(.headline)
            if let battery = snapshot.status?.battery {
                Label("\(battery.percent)% · \(battery.charging ? "Charging" : battery.onAC ? "On power" : "Battery")",
                      systemImage: battery.symbolName)
                    .font(.caption)
            }
            SyncLine(snapshot: snapshot)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CircularView: View {
    let snapshot: MacSnapshot

    var body: some View {
        let percent = snapshot.status?.battery?.percent ?? 0
        Gauge(value: Double(percent), in: 0...100) {
            Image(systemName: "laptopcomputer")
        } currentValueLabel: {
            Text("\(percent)")
        }
        .gaugeStyle(.accessoryCircular)
        .widgetAccentable()
        .opacity(snapshot.isOnline ? 1 : 0.5)
    }
}

// MARK: - Control Center

struct LockMacControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: controlKind("lock")) {
            ControlWidgetButton(action: LockMacIntent()) {
                Label("Lock Mac", systemImage: "lock.laptopcomputer")
            }
        }
        .displayName("Lock Mac")
        .description("Lock your Mac over Tailscale.")
    }
}

struct MacMuteControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: controlKind("mute")) {
            ControlWidgetButton(action: MacMuteIntent()) {
                Label("Mute Mac", systemImage: "speaker.slash.fill")
            }
        }
        .displayName("Mute Mac")
    }
}

struct MacVolumeUpControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: controlKind("volup")) {
            ControlWidgetButton(action: MacVolumeUpIntent()) {
                Label("Mac Volume Up", systemImage: "speaker.plus.fill")
            }
        }
        .displayName("Mac Volume Up")
    }
}

struct MacVolumeDownControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: controlKind("voldown")) {
            ControlWidgetButton(action: MacVolumeDownIntent()) {
                Label("Mac Volume Down", systemImage: "speaker.minus.fill")
            }
        }
        .displayName("Mac Volume Down")
    }
}

struct MacBrightnessUpControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: controlKind("brightup")) {
            ControlWidgetButton(action: MacBrightnessUpIntent()) {
                Label("Mac Brightness Up", systemImage: "sun.max.fill")
            }
        }
        .displayName("Mac Brightness Up")
    }
}

struct MacBrightnessDownControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: controlKind("brightdown")) {
            ControlWidgetButton(action: MacBrightnessDownIntent()) {
                Label("Mac Brightness Down", systemImage: "sun.min.fill")
            }
        }
        .displayName("Mac Brightness Down")
    }
}

struct MacPlayPauseControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: controlKind("playpause")) {
            ControlWidgetButton(action: MacPlayPauseIntent()) {
                Label("Mac Play/Pause", systemImage: "playpause.fill")
            }
        }
        .displayName("Mac Play/Pause")
    }
}

#Preview(as: .systemMedium) {
    MacRemoteWidget()
} timeline: {
    MacEntry(date: .now, snapshot: .preview)
}
