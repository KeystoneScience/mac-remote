import SwiftUI
import WidgetKit

/// Chooses what the widget's four buttons do.
struct WidgetButtonsView: View {
    @State private var buttons = WidgetButtons.load()
    @State private var error: String?

    var body: some View {
        List {
            Section {
                Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                    GridRow { slot(0); slot(1) }
                    GridRow { slot(2); slot(3) }
                }
                .listRowInsets(EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10))
            } header: {
                Text("Tap a button to change it")
            } footer: {
                Text(footer)
            }
            if let error { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            Section {
                Button("Reset to standard buttons") { save(WidgetButtons.standard) }
                    .disabled(buttons == WidgetButtons.standard)
            }
        }
        .navigationTitle("Widget buttons")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var footer: String {
        let mac = ComputerStore.profiles.first.map { "The widget controls \($0.name). " } ?? ""
        return mac + "Go dark & watch turns into Stop while the Mac is being watched. Choosing a button that's already on the widget swaps the two."
    }

    private func slot(_ index: Int) -> some View {
        let action = buttons[index]
        let place = ["Top left", "Top right", "Bottom left", "Bottom right"][index]
        return Menu {
            Picker(place, selection: Binding(
                get: { action },
                set: { save(WidgetButtons.placing($0, at: index, in: buttons)) })
            ) {
                ForEach(WidgetAction.allCases) { Label($0.title(), systemImage: $0.symbol()).tag($0) }
            }
        } label: {
            VStack(spacing: 6) {
                Image(systemName: action.symbol()).font(.title3.weight(.semibold))
                Text(action.title()).font(.footnote.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 72)
        }
        .buttonStyle(.bordered)
        .tint(action == .darkWatch ? .indigo : action == .lock ? .blue : .primary)
        .accessibilityLabel("\(place): \(action.title())")
    }

    private func save(_ new: [WidgetAction]) {
        do {
            try WidgetButtons.save(new)
            buttons = new
            error = nil
            WidgetCenter.shared.reloadAllTimelines()
        } catch { self.error = MacRemote.describe(error) }
    }
}
