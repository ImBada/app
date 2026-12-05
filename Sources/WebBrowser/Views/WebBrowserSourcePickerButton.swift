import SwiftUI

/// Multi-source switcher button in the browser's routing row.
/// Clicking cycles to the next detected source; hovering opens a floating live-GPU
/// thumbnail grid directly underneath (as a non-activating child panel above the Chromium
/// view) rendering zero-copy Metal textures identical to the Deck output.
struct WebBrowserSourcePickerButton: View {
    @ObservedObject var tab: WebBrowserTab
    let media: WebBrowserDetectedMedia

    @StateObject private var controller = SourcePickerPanelController()

    private var isHighlighted: Bool {
        controller.isPresented || controller.isHoveringButton
    }

    var body: some View {
        Button {
            tab.cycleDetectedSource()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 9, weight: .semibold))
                Text("\(media.activeIndex + 1)/\(media.sourceCount)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
            }
            .foregroundColor(isHighlighted ? .cyan : .white.opacity(0.8))
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                WebBrowserChromePalette.shape.fill(
                    isHighlighted ? Color.cyan.opacity(0.16) : WebBrowserChromePalette.control
                )
            )
            .contentShape(WebBrowserChromePalette.shape)
        }
        .buttonStyle(.plain)
        .background(SourcePickerAnchorView(controller: controller))
        .onHover { hovering in
            controller.setButtonHovering(hovering, tab: tab, media: media)
        }
        .onChange(of: tab.id) { _, _ in
            controller.dismissImmediately()
        }
        .onChange(of: tab.sourceMode) { _, _ in
            controller.dismissImmediately()
        }
        .onChange(of: media.sourceCount) { _, newCount in
            if newCount <= 1 {
                controller.dismissImmediately()
            } else if controller.isPresented {
                tab.requestDetectedSourceSnapshots()
                controller.relayoutIfNeeded(tab: tab, media: media)
            }
        }
        .onChange(of: media.activeIndex) { _, _ in
            if controller.isPresented {
                tab.requestDetectedSourceSnapshots()
            }
        }
        .onChange(of: tab.detectedSources.count) { _, _ in
            if controller.isPresented {
                controller.relayoutIfNeeded(tab: tab, media: media)
            }
        }
        .onDisappear {
            controller.dismissImmediately()
        }
    }
}
