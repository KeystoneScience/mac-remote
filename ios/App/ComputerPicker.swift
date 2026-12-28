import SwiftUI

/// The row of computers at the top of the app: one card each, and one to add another.
struct ComputerPicker: View {
    let profiles: [MacRemoteProfile]
    let selectedID: String
    let snapshots: [String: MacSnapshot]
    let onSelect: (MacRemoteProfile) -> Void
    let onDetails: (MacRemoteProfile) -> Void
    let onAdd: () -> Void
    let onRename: (MacRemoteProfile) -> Void
    let onRemove: (MacRemoteProfile) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(profiles) { profile in
                        card(profile).id(profile.id)
                    }
                    addCard
                }
                .padding(.vertical, 4)
            }
            .onAppear { proxy.scrollTo(selectedID) }
            .onChange(of: selectedID) { _, id in withAnimation(.snappy) { proxy.scrollTo(id) } }
        }
        .sensoryFeedback(.selection, trigger: selectedID)
    }

    private func card(_ profile: MacRemoteProfile) -> some View {
        let selected = profile.id == selectedID
        let snapshot = snapshots[profile.id]
        let state = ComputerState(snapshot)
        // A Menu, not .contextMenu: inside a List that would open for the whole row, not this card.
        return Menu {
            Button("Details", systemImage: "info.circle") { onDetails(profile) }
            Button("Rename", systemImage: "pencil") { onRename(profile) }
            Button("Remove", systemImage: "trash", role: .destructive) { onRemove(profile) }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: Self.symbol(profile, snapshot?.status))
                        .font(.title3)
                        .foregroundStyle(selected ? Color.white : .accentColor)
                        .frame(height: 24)
                    Spacer()
                    if selected {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.white).font(.subheadline)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(profile.name).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                    HStack(spacing: 5) {
                        Circle().fill(state.color).frame(width: 7, height: 7)
                        Text(state.text).font(.caption).lineLimit(1)
                            .foregroundStyle(selected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
                    }
                }
            }
            .foregroundStyle(selected ? Color.white : .primary)
            .padding(12)
            .frame(width: 134, alignment: .leading)
            .background(selected ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color(.secondarySystemGroupedBackground)),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        } primaryAction: {
            if selected { onDetails(profile) } else { onSelect(profile) }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(profile.name), \(state.text)")
        .accessibilityHint(selected ? "Shows details" : "Switches to this computer")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private var addCard: some View {
        Button(action: onAdd) {
            VStack(spacing: 6) {
                Image(systemName: "plus").font(.title3.weight(.semibold))
                Text("Add").font(.caption.weight(.medium))
            }
            .foregroundStyle(Color.accentColor)
            .frame(width: 68)
            .frame(maxHeight: .infinity)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.45), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add a computer")
    }

    static func symbol(_ profile: MacRemoteProfile, _ status: MacStatus?) -> String {
        if status?.isLinux == true { return "server.rack" }
        let name = profile.name.lowercased()
        if name.contains("studio") { return "macstudio.fill" }
        if name.contains("mini") { return "macmini.fill" }
        if name.contains("mac pro") { return "macpro.gen3.fill" }
        if let status, status.battery == nil { return "desktopcomputer" }
        return "laptopcomputer"
    }
}

private struct ComputerState {
    var text: String
    var color: Color

    init(_ snapshot: MacSnapshot?) {
        guard let snapshot, snapshot.lastAttempt != nil else {
            (text, color) = ("Checking…", .gray)
            return
        }
        guard snapshot.isOnline else {
            (text, color) = ("Offline", .gray)
            return
        }
        color = .green
        if let battery = snapshot.status?.battery {
            text = "\(battery.percent)%" + (battery.onAC ? " · power" : "")
        } else {
            text = "Online"
        }
    }
}
