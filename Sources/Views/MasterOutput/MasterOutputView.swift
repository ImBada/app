import SwiftUI

struct MasterOutputView: View {
    @ObservedObject var viewModel: MasterOutputViewModel
    let renderer: MasterMixerRenderer
    let syphonService: SyphonOutputService
    @ObservedObject var midi: MIDIViewModel

    /// Leading space the traffic lights take, as in the Layers window. Kept in native full
    /// screen too, where the title bar slides down over the row when the menu bar shows.
    private static let trafficLightInset: CGFloat = 78
    /// Title bar height in native full screen, where the title bar hides with the menu bar.
    private static let fullScreenTitlebarHeight: CGFloat = 28

    var body: some View {
        // The window has a full-size content view: the title row fills the title bar beside the
        // traffic lights, as in the Layers window. It reads the title bar height, which is 0 in
        // native full screen.
        GeometryReader { proxy in
            content(titlebarHeight: proxy.safeAreaInsets.top)
                .ignoresSafeArea(.container, edges: .top)
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
    }

    private func content(titlebarHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            titleRow(titlebarHeight: titlebarHeight)

            // Video + fader side by side
            HStack(spacing: 0) {
                MasterPreviewView(
                    viewModel: viewModel,
                    renderer: renderer,
                    syphonService: syphonService
                )
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)

                // Master opacity fader + toggle — matches video height
                VStack(spacing: 6) {
                    MappableFader(action: .masterOpacity, midi: midi) {
                        VerticalFaderView(
                            value: $viewModel.masterOpacity,
                            onEditingChanged: {
                                midi.setLocalEditing(.masterOpacity, isEditing: $0)
                            }
                        )
                    }

                    MappableButton(action: .masterToggle, midi: midi, perform: {
                        viewModel.masterOpacity = viewModel.masterOpacity > 0 ? 0 : 1
                    }) {
                        Image(systemName: viewModel.masterOpacity > 0 ? "eye" : "eye.slash")
                            .foregroundColor(viewModel.masterOpacity > 0 ? .white : .white.opacity(0.35))
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 6)
            }

            // Bottom bar — A/B decks + crossfader
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Text("A")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(.orange)
                    Picker("", selection: Binding(
                        get: { viewModel.deckA ?? 0 },
                        set: { viewModel.setDeckA($0 == 0 ? nil : $0) }
                    )) {
                        Text("None").tag(0)
                        ForEach(viewModel.availableDeckNumbers, id: \.self) { n in
                            Text("Deck \(n)").tag(n)
                        }
                    }
                    .frame(width: 80)
                    .labelsHidden()
                }

                MappableButton(action: .masterCrossfadeA, midi: midi, perform: {
                    viewModel.crossfade = 0
                }) {
                    Text("A").font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundColor(.orange.opacity(0.7))
                }

                MappableFader(action: .masterCrossfade, midi: midi) {
                    CrossfaderView(
                        value: $viewModel.crossfade,
                        onEditingChanged: {
                            midi.setLocalEditing(.masterCrossfade, isEditing: $0)
                        }
                    )
                }

                MappableButton(action: .masterCrossfadeB, midi: midi, perform: {
                    viewModel.crossfade = 1
                }) {
                    Text("B").font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundColor(.cyan.opacity(0.7))
                }

                HStack(spacing: 4) {
                    Picker("", selection: Binding(
                        get: { viewModel.deckB ?? 0 },
                        set: { viewModel.setDeckB($0 == 0 ? nil : $0) }
                    )) {
                        Text("None").tag(0)
                        ForEach(viewModel.availableDeckNumbers, id: \.self) { n in
                            Text("Deck \(n)").tag(n)
                        }
                    }
                    .frame(width: 80)
                    .labelsHidden()
                    Text("B")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(.cyan)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.black.opacity(0.85))
        }
    }

    /// Title, blend mode and Layers, then fullscreen output and input mapping at the trailing
    /// edge. None of them can be mapped, so they are borderless toolbar buttons. Free space
    /// moves the window, and a double-click there runs the system's title-bar action.
    private func titleRow(titlebarHeight: CGFloat) -> some View {
        let barHeight = titlebarHeight > 0 ? titlebarHeight : Self.fullScreenTitlebarHeight
        return HStack(spacing: ToolbarButtonLook.spacing) {
            Text(MasterOutputWindowController.windowTitle)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white.opacity(0.88))
                .lineLimit(1)
                .fixedSize()
                .offset(y: -PlaylistWindowLayout.toolbarTitleRaise)
                .allowsHitTesting(false)
                .padding(.trailing, 6 - ToolbarButtonLook.spacing)

            ToolbarMenuButton(style: ToolbarPillButtonStyle(), makeMenu: blendModeMenu) {
                HStack(spacing: 5) {
                    // As wide as the longest mode, so the pill and its chevron hold still.
                    ZStack(alignment: .leading) {
                        ForEach(MasterBlendMode.allCases) { Text($0.label).hidden() }
                        Text(viewModel.blendMode.label)
                    }
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                }
            }
            .help("Blend Mode")

            MasterLayersButton(
                isActive: viewModel.isLayersModeEnabled,
                openLayers: { LayersWindowController.shared.showWindow() },
                toggleMode: { viewModel.toggleLayersMode() }
            )

            Spacer(minLength: 0)

            ToolbarMenuButton(
                style: WebBrowserToolbarButtonStyle(isActive: viewModel.isFullscreen, height: 24),
                alignment: .trailing,
                makeMenu: fullscreenMenu
            ) {
                Image(systemName: viewModel.isFullscreen ? "rectangle.on.rectangle.fill" : "rectangle.on.rectangle")
                    .font(.system(size: 13))
            }
            .help("Fullscreen Output")

            WebBrowserToolbarButton(
                icon: "link",
                iconSize: 13,
                isActive: midi.isMappingMode,
                activeColor: .orange,
                height: 24,
                help: "Input Mapping"
            ) {
                midi.toggleMappingMode()
            }
        }
        .padding(.leading, Self.trafficLightInset)
        .padding(.trailing, 6)
        // Centered on the title bar's midline, like the traffic lights; the row runs 2 pt
        // below the title bar to its hairline, as the Layers header does.
        .frame(height: barHeight)
        .padding(.bottom, 2)
        .background(MasterTitleRowDragArea())
        .background(Color(nsColor: FXLook.background))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color(nsColor: FXLook.hairline))
                .frame(height: 1)
        }
    }

    private func blendModeMenu() -> NSMenu {
        let menu = NSMenu()
        for mode in MasterBlendMode.allCases {
            let item = NSMenuItem.webBrowserAction(mode.label) { viewModel.blendMode = mode }
            item.state = viewModel.blendMode == mode ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    private func fullscreenMenu() -> NSMenu {
        let menu = NSMenu()
        let controller = MasterOutputWindowController.shared
        if viewModel.isFullscreen {
            menu.addItem(.webBrowserAction("Exit Fullscreen") { controller.exitFullscreen() })
            menu.addItem(.separator())
        }
        for screen in viewModel.availableScreens {
            let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            let isCurrent = displayID != nil && viewModel.fullscreenDisplayID == displayID
            let item = NSMenuItem.webBrowserAction(screen.localizedName) {
                if isCurrent { controller.exitFullscreen() } else { controller.goFullscreen(on: screen) }
            }
            item.state = isCurrent ? .on : .off
            menu.addItem(item)
        }
        return menu
    }
}

/// Free space of Master Output's title row: drags the window, and a double-click runs the
/// system's title-bar action, as the Layers header does. It moves the window itself, since
/// `performDrag(with:)` does nothing in the 2 pt below the title bar, and takes the first
/// click so a drag coming from another app moves the window at once.
private struct MasterTitleRowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DragView: NSView {
        /// Where the drag started: the mouse and the window's origin, in screen points.
        private var drag: (mouse: NSPoint, origin: NSPoint)?

        override var mouseDownCanMoveWindow: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            drag = nil
            // A full-screen window has no title bar to stand in for.
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            guard event.clickCount == 2 else {
                drag = (window.convertPoint(toScreen: event.locationInWindow), window.frame.origin)
                return
            }
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize": window.performMiniaturize(nil)
            case "None": break
            default: window.performZoom(nil)
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, let drag else { return }
            let mouse = window.convertPoint(toScreen: event.locationInWindow)
            let origin = NSPoint(x: drag.origin.x + mouse.x - drag.mouse.x, y: drag.origin.y + mouse.y - drag.mouse.y)
            let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? window.screen
            window.setFrameOrigin(window.constrainFrameRect(NSRect(origin: origin, size: window.frame.size), to: screen).origin)
        }

        override func mouseUp(with event: NSEvent) {
            drag = nil
        }
    }
}

/// Pill button in Master Output's title row that opens the Layers window and shows
/// whether Layers Mode is active. Option-click or right-click toggles Layers Mode directly.
private struct MasterLayersButton: View {
    let isActive: Bool
    let openLayers: () -> Void
    let toggleMode: () -> Void
    @State private var isHovering = false

    private var fillColor: Color {
        if isActive {
            return Color.cyan.opacity(isHovering ? 0.24 : 0.16)
        }
        return isHovering ? WebBrowserChromePalette.controlHover : WebBrowserChromePalette.control
    }

    private var borderColor: Color {
        isActive ? Color.cyan.opacity(0.38) : Color.clear
    }

    var body: some View {
        Button {
            if NSEvent.modifierFlags.contains(.option) {
                toggleMode()
            } else {
                openLayers()
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "square.3.layers.3d")
                    .font(.system(size: 11, weight: .medium))
                Text("Layers")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundColor(isActive ? .cyan : .white.opacity(0.82))
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(
                WebBrowserChromePalette.shape
                    .fill(fillColor)
                    .overlay(WebBrowserChromePalette.shape.stroke(borderColor, lineWidth: 1))
            )
            .contentShape(WebBrowserChromePalette.shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .contextMenu {
            Button("Open Layers Window") { openLayers() }
            Button(isActive ? "Turn Off Layers Mode" : "Turn On Layers Mode") { toggleMode() }
        }
        .help(isActive
              ? "Master Layers (ON) — Click to open, Option-click to turn off"
              : "Master Layers (OFF) — Click to open, Option-click to turn on")
    }
}

/// Wrapper that makes a fader control mappable.
/// In mapping mode: click selects for input assignment. In normal mode: passthrough.
struct MappableFader<Content: View>: View {
    let action: MIDIAction
    @ObservedObject var midi: MIDIViewModel
    @ViewBuilder let content: () -> Content

    private var isPending: Bool { midi.pendingAction == action }
    private var hasMapping: Bool { midi.store.hasMapping(for: action) }

    var body: some View {
        content()
            .overlay(
                Group {
                    if midi.isMappingMode {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.white.opacity(0.001))
                            .overlay(
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(borderColor, lineWidth: isPending ? 2 : 1)
                            )
                            .onTapGesture {
                                midi.selectActionForMapping(action)
                            }
                    }
                }
            )
            .help(helpText)
    }

    private var borderColor: Color {
        if isPending { return .orange }
        if hasMapping { return .green.opacity(0.6) }
        return .orange.opacity(0.4)
    }

    private var helpText: String {
        if isPending { return "Move a MIDI CC or OSC control to assign..." }
        if midi.isMappingMode { return "Click to assign MIDI CC/OSC → \(action.rawValue)" }
        if let displayString = midi.store.displayString(for: action) {
            return "\(action.rawValue) — \(displayString)"
        }
        return action.rawValue
    }
}

/// Vertical master fader — 0 (bottom) to 1 (top), real-time drag.
private struct VerticalFaderView: View {
    @Binding var value: Float
    var onEditingChanged: (Bool) -> Void = { _ in }
    @State private var isDragging = false

    var body: some View {
        GeometryReader { geo in
            let trackW: CGFloat = 4
            let knobW: CGFloat = 22
            let knobH: CGFloat = 14
            let usable = max(1, geo.size.height - knobH)
            // value 1 = top, 0 = bottom
            let clampedValue = max(0, min(1, value))
            let y = knobH / 2 + usable * CGFloat(1 - clampedValue)

            ZStack {
                // Track
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.white.opacity(0.15))
                    .frame(width: trackW)

                // Knob
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.white.opacity(isDragging ? 0.95 : 0.75))
                    .frame(width: knobW, height: knobH)
                    .position(x: geo.size.width / 2, y: y)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        isDragging = true
                        onEditingChanged(true)
                        let pct = Float(1 - (drag.location.y - knobH / 2) / usable)
                        value = max(0, min(1, pct))
                    }
                    .onEnded { _ in
                        isDragging = false
                        onEditingChanged(false)
                    }
            )
        }
        .frame(width: 28)
        .onDisappear { onEditingChanged(false) }
    }
}

/// DJ-style crossfader — no directional tint, real-time drag updates.
private struct CrossfaderView: View {
    @Binding var value: Float
    var onEditingChanged: (Bool) -> Void = { _ in }
    @State private var isDragging = false

    var body: some View {
        GeometryReader { geo in
            let trackH: CGFloat = 4
            let knobW: CGFloat = 14
            let knobH: CGFloat = 22
            let usable = max(1, geo.size.width - knobW)
            let clampedValue = max(0, min(1, value))
            let x = knobW / 2 + usable * CGFloat(clampedValue)

            ZStack {
                // Track
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.white.opacity(0.15))
                    .frame(height: trackH)

                // Center tick
                Rectangle()
                    .fill(Color.white.opacity(0.3))
                    .frame(width: 1, height: trackH + 6)

                // Knob
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.white.opacity(isDragging ? 0.95 : 0.75))
                    .frame(width: knobW, height: knobH)
                    .position(x: x, y: geo.size.height / 2)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        isDragging = true
                        onEditingChanged(true)
                        let px = drag.location.x - knobW / 2
                        var pct = Float(px / usable)
                        // Magnetic snap to 0/1 within 3px of edges
                        if px < 3 { pct = 0 }
                        else if px > usable - 3 { pct = 1 }
                        value = max(0, min(1, pct))
                    }
                    .onEnded { _ in
                        isDragging = false
                        onEditingChanged(false)
                    }
            )
        }
        .frame(height: 28)
        .onDisappear { onEditingChanged(false) }
    }
}
