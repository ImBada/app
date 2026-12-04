import SwiftUI

struct WebBrowserDeckRoutingButton: View {
    let deckNum: Int
    let isBoundHere: Bool
    let isBoundElsewhere: Bool
    let helpText: String
    let action: () -> Void

    @State private var isHovering = false

    private var dotColor: Color {
        if isBoundHere { return .cyan }
        if isBoundElsewhere { return .orange.opacity(0.9) }
        return .white.opacity(isHovering ? 0.45 : 0.25)
    }

    private var textColor: Color {
        if isBoundHere { return .cyan }
        if isBoundElsewhere { return .white.opacity(isHovering ? 0.92 : 0.78) }
        return .white.opacity(isHovering ? 0.92 : 0.72)
    }

    private var fillColor: Color {
        if isBoundHere { return Color.cyan.opacity(isHovering ? 0.24 : 0.18) }
        if isHovering { return Color.white.opacity(0.11) }
        return Color.white.opacity(0.055)
    }

    private var strokeColor: Color {
        if isBoundHere { return Color.cyan.opacity(isHovering ? 0.75 : 0.55) }
        if isBoundElsewhere { return Color.orange.opacity(isHovering ? 0.55 : 0.30) }
        return Color.white.opacity(isHovering ? 0.16 : 0.08)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 5, height: 5)
                Text("\(deckNum)")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
            }
            .foregroundColor(textColor)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 5).fill(fillColor))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(strokeColor, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(helpText)
    }
}
