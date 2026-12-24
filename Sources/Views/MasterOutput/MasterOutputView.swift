import SwiftUI

struct MasterOutputView: View {
    @ObservedObject var viewModel: MasterOutputViewModel
    let renderer: MasterMixerRenderer
    let syphonService: SyphonOutputService
    @ObservedObject var midi: MIDIViewModel

    /// Leading space the traffic lights take, as in the Layers window.
    private static let trafficLightInset = WindowChrome.trafficLightInset
    private static let controlHeight = WindowChrome.headerControlHeight

    var body: some View {
        // The window has a full-size content view: the title row fills the title bar beside the
        // traffic lights, as in the Layers and Playlist windows.
        content
            .ignoresSafeArea(.container, edges: .top)
            .background(Color.black)
            .preferredColorScheme(.dark)
    }

    private var content: some View {
        VStack(spacing: 0) {
            titleRow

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

                    // While it waits for Quantize it turns between what it is and what it will be.
                    let isOn = viewModel.pressLook.masterIsOn ?? (viewModel.masterOpacity > 0)
                    MappableButton(action: .masterToggle, midi: midi, perform: { viewModel.pressMasterToggle() }) {
                        Image(systemName: isOn ? "eye" : "eye.slash")
                            .foregroundColor(isOn ? .white : .white.opacity(0.35))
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

                crossfadeButton("A", action: .masterCrossfadeA, target: 0, color: .orange)

                MappableFader(action: .masterCrossfade, midi: midi) {
                    CrossfaderView(
                        fader: viewModel.fader,
                        setValue: { viewModel.crossfade = $0 },
                        onEditingChanged: {
                            midi.setLocalEditing(.masterCrossfade, isEditing: $0)
                        }
                    )
                }

                crossfadeButton("B", action: .masterCrossfadeB, target: 1, color: .cyan)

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

                if Ver2Features.isEnabled {
                    Rectangle()
                        .fill(Color.white.opacity(0.15))
                        .frame(width: 1, height: 20)
                    fadeLengthButton
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.black.opacity(0.85))
        }
    }

    /// → A or → B. It stays lit while the fader goes there, and blinks while that waits for Quantize.
    private func crossfadeButton(_ title: String, action: MIDIAction, target: Float, color: Color) -> some View {
        let isLit = viewModel.pressLook.crossfadeTarget == target
        return MappableButton(action: action, midi: midi, isActive: isLit, activeBorderColor: color, perform: {
            viewModel.pressCrossfade(to: target)
        }) {
            Text(title).font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundColor(color.opacity(isLit ? 1 : 0.7))
        }
    }

    /// How long A and B take. Named and set apart, or it would read as deck B's.
    private var fadeLengthButton: some View {
        ChoicePillButton(label: "Fade", choices: MasterOutputViewModel.fadeLengths,
                         title: MasterOutputViewModel.fadeLengthTitle, menuTitle: MasterOutputViewModel.fadeLengthMenuTitle,
                         selection: viewModel.fadeBeats,
                         help: "How long the crossfader takes to A or B when you press them, in the BPM Clock's beats") {
            viewModel.fadeBeats = $0
        }
        .fixedSize()
    }

    /// Opens the Effects window on the Master tab; cyan while an effect is on, as on a deck.
    private var effectsButton: some View {
        Button {
            EffectsWindowController.shared.show(for: nil)
        } label: {
            Text("FX").font(.system(size: 11, weight: .bold))
        }
        .buttonStyle(WebBrowserToolbarButtonStyle(isActive: viewModel.hasActiveFX, height: Self.controlHeight))
        .help("Effects (⌘E)")
    }

    /// Title, blend mode and Layers, then Effects, fullscreen output and input mapping at the trailing
    /// edge. None of them can be mapped, so they are borderless toolbar buttons. Free space
    /// moves the window, and a double-click there runs the system's title-bar action.
    private var titleRow: some View {
        HStack(spacing: ToolbarButtonLook.spacing) {
            Text(MasterOutputWindowController.windowTitle)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white.opacity(0.88))
                .lineLimit(1)
                .fixedSize()
                .offset(y: -PlaylistWindowLayout.toolbarTitleRaise)
                .allowsHitTesting(false)
                .padding(.trailing, 6 - ToolbarButtonLook.spacing)

            ChoicePillButton(choices: MasterBlendMode.allCases, title: \.label, selection: viewModel.blendMode,
                             help: "Blend Mode", height: Self.controlHeight) {
                viewModel.blendMode = $0
            }

            if Ver2Features.isEnabled {
                MasterLayersButton(
                    isActive: viewModel.isLayersModeEnabled,
                    openLayers: { LayersWindowController.shared.showWindow() },
                    toggleMode: { viewModel.toggleLayersMode() }
                )
            }

            Spacer(minLength: 0)

            if Ver2Features.isEnabled { effectsButton }

            ToolbarMenuButton(
                style: WebBrowserToolbarButtonStyle(isActive: viewModel.isFullscreen, height: Self.controlHeight),
                alignment: .trailing,
                makeMenu: fullscreenMenu
            ) {
                Image(systemName: viewModel.isFullscreen ? "rectangle.on.rectangle.fill" : "rectangle.on.rectangle")
                    .font(.system(size: 13))
            }
            .help("Fullscreen Output")

            InputMappingToolbarButton(midi: midi, height: Self.controlHeight)
        }
        .padding(.leading, Self.trafficLightInset)
        .padding(.trailing, 6)
        // The same header as the Layers and Playlist windows: the row, then the hairline under it.
        .frame(height: WindowChrome.headerHeight)
        .padding(.bottom, 1)
        .background(WindowDragBackground())
        .background(Color(nsColor: FXLook.background))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color(nsColor: FXLook.hairline))
                .frame(height: 1)
        }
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
            .frame(height: WindowChrome.headerControlHeight)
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
    /// Where the knob is: a fade moves it, and only this view follows.
    @ObservedObject var fader: MasterFaderPosition
    let setValue: (Float) -> Void
    var onEditingChanged: (Bool) -> Void = { _ in }
    @State private var isDragging = false

    var body: some View {
        GeometryReader { geo in
            let trackH: CGFloat = 4
            let knobW: CGFloat = 14
            let knobH: CGFloat = 22
            let usable = max(1, geo.size.width - knobW)
            let clampedValue = max(0, min(1, fader.value))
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
                        setValue(max(0, min(1, pct)))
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
