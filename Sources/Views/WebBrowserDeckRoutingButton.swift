import SwiftUI

/// One Deck button in the browser's routing row, shaped like the top area's other controls: a
/// Deck fed by this tab is highlighted, one fed by another tab has an orange number.
struct WebBrowserDeckRoutingButton: View {
    let deckNum: Int
    let isBoundHere: Bool
    let isBoundElsewhere: Bool
    let helpText: String
    let action: () -> Void

    @State private var isHovering = false

    private var textColor: Color {
        if isBoundHere { return .cyan }
        if isBoundElsewhere { return .orange.opacity(isHovering ? 1 : 0.85) }
        return .white.opacity(isHovering ? 0.92 : 0.6)
    }

    private var fillColor: Color {
        if isBoundHere { return Color.cyan.opacity(isHovering ? 0.24 : 0.16) }
        return isHovering ? WebBrowserChromePalette.controlHover : WebBrowserChromePalette.control
    }

    var body: some View {
        Button(action: action) {
            Text("\(deckNum)")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundColor(textColor)
                .frame(minWidth: 28)
                .frame(height: 24)
                .background(WebBrowserChromePalette.shape.fill(fillColor))
                .contentShape(WebBrowserChromePalette.shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(helpText)
    }
}
