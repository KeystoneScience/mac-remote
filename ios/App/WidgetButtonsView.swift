import SwiftUI

/// The widget's four buttons, on Home. Tap one to use it, hold it to change it here and on the widget.
struct WidgetButtonsCard: View {
    @EnvironmentObject private var mac: MacController
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Grid(horizontalSpacing: 8, verticalSpacing: 8) {
            GridRow { button(0); button(1) }
            GridRow { button(2); button(3) }
        }
        .padding(10)
        .background { WidgetBackground().clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous)) }
        .sensoryFeedback(.selection, trigger: mac.widgetButtons)
    }

    private func button(_ slot: Int) -> some View {
        let action = mac.widgetButtons[slot]
        let on = action.isOn(mac.status)
        let pending = mac.isPending(action)
        let unavailable = action == .darkWatch && !on && mac.status?.brightness == nil
        return Menu {
            Picker("Change button", selection: Binding(
                get: { action },
                set: { mac.setWidgetButtons(WidgetButtons.placing($0, at: slot, in: mac.widgetButtons)) })
            ) {
                ForEach(WidgetAction.allCases) { Label($0.title(), systemImage: $0.symbol()).tag($0) }
            }
            if mac.widgetButtons != WidgetButtons.standard {
                Button("Reset all four", systemImage: "arrow.counterclockwise") { mac.setWidgetButtons(WidgetButtons.standard) }
            }
        } label: {
            VStack(spacing: 5) {
                ZStack {
                    Image(systemName: action.symbol(on: on)).opacity(pending ? 0 : 1)
                    if pending { ProgressView().tint(action.foreground(on: on)) }
                }
                .font(.title3.weight(.semibold))
                .frame(height: 24)
                Text(action.title(on: on)).font(.footnote.weight(.medium)).lineLimit(2).multilineTextAlignment(.center)
            }
            .foregroundStyle(action.foreground(on: on).opacity(unavailable ? 0.5 : 1))
            .padding(.horizontal, 6).padding(.vertical, 9)
            .frame(maxWidth: .infinity, minHeight: 66, maxHeight: .infinity)
            .background(action.fill(on: on, in: scheme), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        } primaryAction: {
            if unavailable { mac.show("This Mac has no built-in screen to darken") } else { mac.run(action) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(action.title(on: on))
        .accessibilityHint("Touch and hold to change this button")
    }
}
