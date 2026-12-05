import SwiftUI

struct WebBrowserCueButton: View {
    let tabID: UUID
    let isActive: Bool
    let isEnabled: Bool
    let cuePointFormatted: String
    let onPress: () -> Void
    let onRelease: () -> Void
    let onSetCueHere: () -> Void

    @State private var isPressed = false
    @State private var isHovering = false

    private var highlight: Bool { (isPressed || isActive) && isEnabled }

    private var textColor: Color {
        if !isEnabled { return .white.opacity(0.22) }
        return highlight ? .orange : .white.opacity(0.85)
    }

    private var fillColor: Color {
        if highlight { return Color.orange.opacity(0.18) }
        return isHovering && isEnabled ? Color.white.opacity(0.12) : Color.white.opacity(0.06)
    }

    private var strokeColor: Color {
        highlight ? Color.orange.opacity(0.6) : Color.white.opacity(0.08)
    }

    var body: some View {
        Text("CUE")
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundColor(textColor)
            .frame(width: 34, height: 24)
            .background(RoundedRectangle(cornerRadius: 5).fill(fillColor))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(strokeColor, lineWidth: 1))
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard isEnabled, !isPressed else { return }
                        isPressed = true
                        onPress()
                    }
                    .onEnded { _ in
                        guard isPressed else { return }
                        isPressed = false
                        onRelease()
                    }
            )
            .contextMenu {
                Button("Set CUE Point Here") {
                    onSetCueHere()
                }
                .disabled(!isEnabled)
            }
            .onDisappear {
                if isPressed {
                    isPressed = false
                    onRelease()
                }
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled, isPressed {
                    isPressed = false
                    onRelease()
                }
            }
            .onChange(of: tabID) { _, _ in
                isPressed = false
            }
            .help("CUE (\(cuePointFormatted)) — Hold while paused to preview, press while playing to jump back. Right-click to set CUE here.")
    }
}
