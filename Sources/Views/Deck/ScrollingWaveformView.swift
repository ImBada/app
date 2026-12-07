import SwiftUI

// MARK: - DJ-style scrolling waveform (zoomed in, centered on playhead)

struct ScrollingWaveformView: View {
    let waveformData: WaveformData?
    let renderer: MetalRenderer?
    let playerViewModel: PlayerViewModel?
    var onRateChange: ((Float) -> Void)?
    var midi: MIDIViewModel?

    @State private var currentRate: Float = 1.0
    @State private var scratchStartPosition: Double = 0
    @State private var scratchVisibleFraction: Double = 0
    @State private var isScratchDragging: Bool = false
    @State private var showHint: Bool = false
    @State private var visibleSamples: Int = UserDefaults.standard.object(forKey: "VJDeck.waveformZoom") as? Int ?? 200
    @State private var showZoomLabel: Bool = false
    @State private var zoomLabelTask: Task<Void, Never>?

    private static let hintShownKey = DeckTutorialState.shownKey

    private func changeZoom(delta: Int) {
        visibleSamples = max(50, min(600, visibleSamples + delta))
        UserDefaults.standard.set(visibleSamples, forKey: "VJDeck.waveformZoom")
        withAnimation(.easeIn(duration: 0.1)) { showZoomLabel = true }
        zoomLabelTask?.cancel()
        zoomLabelTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) { showZoomLabel = false }
        }
    }

    private func dismissHint() {
        withAnimation(.easeOut(duration: 0.35)) { showHint = false }
        UserDefaults.standard.set(true, forKey: Self.hintShownKey)
        NotificationCenter.default.post(name: .dismissWaveformHint, object: nil)
    }

    private func finishInteraction() {
        if isScratchDragging {
            playerViewModel?.endScratch()
        }
        isScratchDragging = false
        scratchVisibleFraction = 0
        if currentRate != 1.0 {
            currentRate = 1.0
            onRateChange?(1.0)
        }
    }

    private var isPaused: Bool {
        playerViewModel?.playbackState != .playing
    }

    /// A routed web video has no waveform, so the strip shows its speed controls instead.
    private var showsWebSpeedPad: Bool {
        (waveformData?.samples.isEmpty ?? true)
            && playerViewModel?.browserVideoLinked == true
            && midi?.isMappingMode != true
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                // Waveform rendered off main thread via Metal
                if let renderer = renderer, let pvm = playerViewModel,
                   let waveformData, !waveformData.isEmpty {
                    WaveformMetalView(
                        samples: waveformData.samples,
                        bands: waveformData.bands,
                        renderer: renderer,
                        playerViewModel: pvm,
                        visibleSamples: visibleSamples
                    )
                    .allowsHitTesting(false)
                    .zIndex(0)
                } else {
                    Rectangle()
                        .fill(Color(red: 0.05, green: 0.05, blue: 0.07))
                        .zIndex(0)
                }

                if let data = waveformData, !data.isEmpty {
                    // Cue point is now rendered in the Metal shader alongside markers
                    // to avoid timing discrepancy between SwiftUI overlay and GPU rendering.

                    // Center playhead line
                    Rectangle()
                        .fill(Color.red.opacity(0.9))
                        .frame(width: 2)
                        .shadow(color: .red.opacity(0.5), radius: 3)
                        .zIndex(1)
                }

                if showsWebSpeedPad, let pvm = playerViewModel {
                    WebVideoSpeedPad(
                        player: pvm,
                        pressedRate: currentRate == 1.0 ? nil : currentRate,
                        edgeWidth: 44
                    )
                    .allowsHitTesting(false)
                    .zIndex(2)
                }

                // Mapping overlay for Slow / Jog Wheel / Fast
                if let midi = midi, midi.isMappingMode {
                    Color.clear
                        .overlay {
                            HStack(spacing: 8) {
                                MappableButton(action: .nudgeSlow, midi: midi) {} label: {
                                    Text("◀ SLOW")
                                        .font(.system(size: 11, weight: .bold))
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)

                                VStack(spacing: 2) {
                                    JogMappingTarget(
                                        action: .jogWheel,
                                        title: "JOG (NORMAL)",
                                        midi: midi
                                    )
                                    JogMappingTarget(
                                        action: .jogRing,
                                        title: "JOG (RING)",
                                        midi: midi
                                    )
                                }
                                .frame(width: max(72, min(110, geometry.size.width * 0.24)))
                                .frame(maxHeight: .infinity)

                                MappableButton(action: .nudgeFast, midi: midi) {} label: {
                                    Text("FAST ▶")
                                        .font(.system(size: 11, weight: .bold))
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                }
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.6))
                            .cornerRadius(4)
                        }
                        .zIndex(3)
                }

                // Right-click to toggle marker at playhead
                RightClickOverlay { _ in
                    playerViewModel?.toggleMarker(at: playerViewModel?.normalizedPosition ?? 0)
                }
                .zIndex(4)

                // Paused: show Slow/Fast zone indicators (visual only)
                if isPaused, midi?.isMappingMode != true, !showsWebSpeedPad {
                    HStack(spacing: 0) {
                        Text("◀")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white.opacity(0.5))
                            .frame(width: 44)
                        Spacer()
                        Text("▶")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white.opacity(0.5))
                            .frame(width: 44)
                    }
                    .allowsHitTesting(false)
                    .zIndex(5)
                }

                // First-launch hint overlay
                ZStack {
                    Color.black.opacity(0.75)

                    HStack(spacing: 0) {
                        VStack(spacing: 4) {
                            Text("◀ SLOW")
                                .font(.system(size: 13, weight: .bold, design: .monospaced))
                            Text("Hold to slow down")
                                .font(.system(size: 10))
                                .foregroundColor(.white.opacity(0.6))
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        Rectangle().fill(.white.opacity(0.15)).frame(width: 1)

                        VStack(spacing: 6) {
                            Text("Hold left/right while playing")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        Rectangle().fill(.white.opacity(0.15)).frame(width: 1)

                        VStack(spacing: 4) {
                            Text("FAST ▶")
                                .font(.system(size: 13, weight: .bold, design: .monospaced))
                            Text("Hold to speed up")
                                .font(.system(size: 10))
                                .foregroundColor(.white.opacity(0.6))
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .foregroundColor(.white)
                }
                .cornerRadius(4)
                .contentShape(Rectangle())
                .onTapGesture {
                    dismissHint()
                }
                .opacity(showHint ? 1 : 0)
                .allowsHitTesting(showHint)
                .zIndex(7)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let buttonWidth: CGFloat = 44
                        let x = value.startLocation.x
                        let onButton = x < buttonWidth || x > geometry.size.width - buttonWidth

                        if isPaused && onButton {
                            // Paused + edge zone: rate change (identical to original code)
                            let isLeft = x < geometry.size.width / 2
                            let rate: Float = isLeft ? AppSettings.shared.slowRate : AppSettings.shared.fastRate
                            if currentRate != rate {
                                currentRate = rate
                                onRateChange?(rate)
                            }
                        } else if isPaused {
                            // Paused + center: scratch with audio
                            if !isScratchDragging {
                                isScratchDragging = true
                                scratchStartPosition = playerViewModel?.normalizedPosition ?? 0
                                if let samples = waveformData?.samples, !samples.isEmpty {
                                    scratchVisibleFraction = Double(visibleSamples) / Double(samples.count)
                                } else {
                                    // No waveform (a routed web video): the strip spans about 10 seconds.
                                    let duration = playerViewModel?.durationSeconds ?? 0
                                    scratchVisibleFraction = duration > 0 ? min(1, 10 / duration) : 0
                                }
                                playerViewModel?.startScratch()
                            }
                            let dragDelta = Double(value.translation.width) / Double(geometry.size.width)
                            let newPos = max(0, min(1, scratchStartPosition - dragDelta * scratchVisibleFraction))
                            playerViewModel?.scratchSeek(toNormalized: newPos)
                        } else {
                            // Playing: rate change (original behavior)
                            let isLeft = value.location.x < geometry.size.width / 2
                            let rate: Float = isLeft ? AppSettings.shared.slowRate : AppSettings.shared.fastRate
                            if currentRate != rate {
                                currentRate = rate
                                onRateChange?(rate)
                            }
                        }
                    }
                    .onEnded { _ in
                        finishInteraction()
                    }
            )
            // Zoom controls sit in a dedicated overlay above the Metal NSView and strip drag
            // gesture so they reliably reappear and stay clickable once a web waveform loads.
            .overlay(alignment: .top) {
                HStack {
                    if showZoomLabel {
                        Text("\(Int(round(200.0 / Double(visibleSamples) * 100)))%")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.5))
                            .padding(.leading, 6)
                            .transition(.opacity)
                    }
                    Spacer()
                    HStack(spacing: 0) {
                        Button { changeZoom(delta: 50) } label: {
                            Image(systemName: "minus")
                                .font(.system(size: 9, weight: .bold))
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                        }
                        Button { changeZoom(delta: -50) } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 9, weight: .bold))
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.white.opacity(0.4))
                }
                .opacity(showsWebSpeedPad || showHint || midi?.isMappingMode == true ? 0 : 1)
                .allowsHitTesting(!showsWebSpeedPad && !showHint && midi?.isMappingMode != true)
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .onAppear {
                if !UserDefaults.standard.bool(forKey: Self.hintShownKey) {
                    withAnimation(.easeIn(duration: 0.3)) {
                        showHint = true
                    }
                }
            }
            .onChange(of: waveformData?.samples.isEmpty) { _, empty in
                if empty == false, !UserDefaults.standard.bool(forKey: Self.hintShownKey) {
                    withAnimation(.easeIn(duration: 0.3)) { showHint = true }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .showWaveformHint)) { _ in
                withAnimation(.easeIn(duration: 0.3)) { showHint = true }
            }
            .onReceive(NotificationCenter.default.publisher(for: .dismissWaveformHint)) { _ in
                withAnimation(.easeOut(duration: 0.35)) { showHint = false }
            }
        }
        .frame(minHeight: 15, maxHeight: 80)
        .clipped()
        .onDisappear {
            finishInteraction()
            zoomLabelTask?.cancel()
            zoomLabelTask = nil
        }
    }
}

/// Speed controls drawn where a routed web video's waveform would be. The zones match the strip's
/// gestures: while playing, holding the left or right half nudges slower or faster; while paused, the
/// edges scrub backward or forward and dragging the middle scrubs.
private struct WebVideoSpeedPad: View {
    @ObservedObject var player: PlayerViewModel
    @ObservedObject private var settings = AppSettings.shared
    /// The nudge the strip's own drag is holding, if any.
    let pressedRate: Float?
    let edgeWidth: CGFloat

    private enum Side { case slow, fast }

    private var isPlaying: Bool { player.playbackState == .playing }
    private var nudgeRate: Float? { pressedRate ?? player.activeNudgeRate }

    private func isActive(_ side: Side) -> Bool {
        guard let rate = nudgeRate else { return false }
        return side == .slow ? rate < 1 : rate > 1
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let zoneWidth = isPlaying ? width / 2 : min(edgeWidth, width / 3)
            let isCompact = geometry.size.height < 40
            ZStack {
                HStack(spacing: 0) {
                    zone(.slow, width: zoneWidth, compact: isCompact)
                    Spacer(minLength: 0)
                    zone(.fast, width: zoneWidth, compact: isCompact)
                }
                readout(compact: isCompact)
                    .frame(maxWidth: isPlaying ? width * 0.4 : max(0, width - zoneWidth * 2 - 8))
            }
            .frame(width: width, height: geometry.size.height)
        }
        .animation(.easeInOut(duration: 0.15), value: isPlaying)
        .animation(.easeOut(duration: 0.08), value: nudgeRate)
    }

    private func zone(_ side: Side, width: CGFloat, compact: Bool) -> some View {
        let active = isActive(side)
        let rate = side == .slow ? settings.slowRate : settings.fastRate
        let icon = side == .slow ? "backward.fill" : "forward.fill"
        let title = side == .slow ? "SLOW" : "FAST"
        return ZStack {
            Rectangle()
                .fill(active ? Color.orange.opacity(0.28) : Color.white.opacity(0.035))
            if isPlaying {
                HStack(spacing: 5) {
                    if side == .fast { Spacer(minLength: 0) }
                    if side == .slow { Image(systemName: icon) }
                    VStack(alignment: side == .slow ? .leading : .trailing, spacing: 1) {
                        Text(title)
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                        if !compact {
                            Text(String(format: "%.2f×", rate))
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .opacity(0.7)
                        }
                    }
                    if side == .fast { Image(systemName: icon) }
                    if side == .slow { Spacer(minLength: 0) }
                }
                .font(.system(size: 10, weight: .bold))
                .padding(.horizontal, 10)
            } else {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .bold))
            }
        }
        .foregroundColor(active ? .orange : .white.opacity(0.45))
        .frame(width: width)
        .overlay(alignment: side == .slow ? .trailing : .leading) {
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(width: 1)
        }
    }

    private func readout(compact: Bool) -> some View {
        let rate = player.currentRate
        let isShifted = abs(rate - 1) > 0.0001
        return VStack(spacing: compact ? 0 : 2) {
            Text(String(format: "%.2f×", rate))
                .font(.system(size: compact ? 11 : 17, weight: .bold, design: .monospaced))
                .foregroundColor(isShifted ? .orange : .white.opacity(0.85))
                .monospacedDigit()
            if !compact {
                Text(hint)
                    .font(.system(size: 8, weight: .semibold, design: .rounded))
                    .foregroundColor(.white.opacity(0.4))
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .padding(.horizontal, 8)
        .padding(.vertical, compact ? 1 : 4)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(Color(red: 0.05, green: 0.05, blue: 0.07).opacity(0.92))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .stroke(isShifted ? Color.orange.opacity(0.5) : Color.white.opacity(0.1), lineWidth: 1)
        )
    }

    private var hint: String {
        if isPlaying { return "HOLD ◀ ▶ TO NUDGE" }
        return player.hasSeekableTimeline ? "DRAG TO SCRUB" : "PAUSED"
    }
}

private struct JogMappingTarget: View {
    let action: MIDIAction
    let title: String
    @ObservedObject var midi: MIDIViewModel
    @State private var isHovering = false

    private var isPending: Bool { midi.pendingAction == action }
    private var hasMapping: Bool { midi.store.hasMapping(for: action) }

    var body: some View {
        Menu {
            Section("Recommended") {
                Button("Pioneer CDJ (NXS / NXS2 / 3000)") {
                    midi.selectJogForMapping(action, mode: .centeredVelocity)
                }
                Button("Common DJ controller (65 / 63)") {
                    midi.selectJogForMapping(action, mode: .binaryOffset)
                }
            }
            Section("Other MIDI formats") {
                Button("Relative encoder (1 / 127)") {
                    midi.selectJogForMapping(action, mode: .twosComplement)
                }
                Button("Signed encoder (1 / 65)") {
                    midi.selectJogForMapping(action, mode: .signedBit)
                }
                Button("Absolute position (0…127)") {
                    midi.selectJogForMapping(action, mode: .absolute)
                }
            }
        } label: {
            Text(isPending ? "TURN SLOW ↻" : title)
                .font(.system(size: 10, weight: .bold))
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 4)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(minWidth: 24, maxWidth: .infinity, minHeight: 18, maxHeight: 18)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(backgroundColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .stroke(borderColor, lineWidth: isPending ? 2 : 1)
        )
        .onHover { isHovering = $0 }
        .help(helpText)
    }

    private var backgroundColor: Color {
        if isPending { return .orange.opacity(0.3) }
        if hasMapping { return .green.opacity(isHovering ? 0.25 : 0.12) }
        return .orange.opacity(isHovering ? 0.15 : 0.08)
    }

    private var borderColor: Color {
        if isPending { return .orange }
        if hasMapping { return .green.opacity(0.6) }
        return .orange.opacity(0.4)
    }

    private var helpText: String {
        if isPending { return "Turn the MIDI jog wheel clockwise slowly to assign..." }
        if let mode = midi.store.midiMapping(for: action)?.relativeMode {
            return "\(title) — \(mode.displayName)"
        }
        return "CDJ: choose Pioneer CDJ; other devices: try Common DJ controller"
    }
}
