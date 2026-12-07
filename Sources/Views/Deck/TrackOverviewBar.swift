import SwiftUI

// MARK: - Thin track overview bar (full track, no waveform detail)

struct TrackOverviewBar: View {
    let waveformData: WaveformData?
    /// Observed only by the playhead and played region, not the whole bar.
    let clock: PlaybackClock
    let onSeek: (Double) -> Void
    var isPlaying: Bool = false
    var playerViewModel: PlayerViewModel? = nil
    /// Normalized synced position (0–1) for showing sync range overlay
    var syncedPosition: Double? = nil
    /// Video duration for computing ±10s range width
    var videoDuration: Double = 0
    /// true when sync is in listening/re-searching state
    var syncListening: Bool = false
    var syncOutsideRange: Bool = false

    @State private var isDragging = false
    @State private var dragPosition: Double = 0
    @State private var isPreviewSeeking = false
    @State private var showMarkerHint = false

    private enum DragTarget: Equatable {
        case seek
        case rangeEdge(PlaybackRange.Edge)
    }

    /// Chosen when a drag starts; nil while no drag is active.
    @State private var dragTarget: DragTarget?
    @State private var didMoveRangeEdge = false
    @State private var hoveredRangeEdge: PlaybackRange.Edge?
    /// Identifies the gesture `dragTarget` belongs to.
    @State private var dragStartLocation: CGPoint?

    private static let hintShownKey = DeckTutorialState.shownKey
    /// Pointer distance at which a range bracket takes a drag instead of seeking.
    private static let rangeBracketHitWidth: CGFloat = 6
    private static let rangeBracketWidth: CGFloat = 6

    /// The dragged position while seeking; otherwise the playhead follows the clock.
    private var draggedPosition: Double? {
        isDragging ? dragPosition : nil
    }

    private func commitPreviewSeekIfNeeded() {
        guard isPreviewSeeking else { return }
        playerViewModel?.commitPreviewSeek()
        isPreviewSeeking = false
        isDragging = false
    }

    /// Snap position to the nearest marker, hot cue, or cue point within magnetic range.
    private func snapToMarker(_ pos: Double, width: CGFloat) -> Double {
        guard AppSettings.shared.markerMagnetic,
              let pvm = playerViewModel else { return pos }
        let snapPixels: CGFloat = 6
        let snapThreshold = Double(snapPixels / width)
        var closest = pos
        var closestDist = Double.greatestFiniteMagnitude
        let snapTargets = pvm.markers + pvm.hotCues.compactMap { $0 }
        for marker in snapTargets {
            let dist = abs(marker - pos)
            if dist < closestDist {
                closestDist = dist
                closest = marker
            }
        }
        if let cue = pvm.cuePoint, pvm.durationSeconds > 0 {
            let cueNorm = cue / pvm.durationSeconds
            let dist = abs(cueNorm - pos)
            if dist < closestDist {
                closestDist = dist
                closest = cueNorm
            }
        }
        return closestDist < snapThreshold ? closest : pos
    }

    /// The snapped seek target under `x`, kept inside the playback range so
    /// the playhead is drawn where playback actually lands.
    private func seekPosition(atX x: CGFloat, width: CGFloat) -> Double {
        let pos = snapToMarker(max(0, min(1, x / width)), width: width)
        return playerViewModel?.clampedToPlaybackRange(pos) ?? pos
    }

    private var isDraggingRangeEdge: Bool {
        if case .rangeEdge = dragTarget { return true }
        return false
    }

    private var editableRange: PlaybackRange? {
        guard let pvm = playerViewModel, pvm.canEditPlaybackRange else { return nil }
        return pvm.playbackRange ?? .full
    }

    /// The range bracket under `x`, preferring the side of the range it is on.
    private func rangeEdge(near x: CGFloat, width: CGFloat) -> PlaybackRange.Edge? {
        guard let range = editableRange, width > 0 else { return nil }
        let startX = width * range.start
        let endX = width * range.end
        let edge: PlaybackRange.Edge
        if x <= startX {
            edge = .start
        } else if x >= endX {
            edge = .end
        } else {
            edge = x - startX <= endX - x ? .start : .end
        }
        let edgeX = edge == .start ? startX : endX
        return abs(x - edgeX) <= Self.rangeBracketHitWidth ? edge : nil
    }

    private func moveRangeEdge(_ edge: PlaybackRange.Edge, toX x: CGFloat, width: CGFloat) {
        guard let pvm = playerViewModel else { return }
        let pos = snapToMarker(max(0, min(1, x / width)), width: width)
        pvm.setPlaybackRangeEdge(edge, to: pos, persist: false)
        // Paused: show the frame at the edge being placed.
        let edgePosition = (pvm.playbackRange ?? .full).position(of: edge)
        if !isPlaying, abs(pvm.normalizedPosition - edgePosition) > 1e-6 {
            onSeek(edgePosition)
        }
    }

    private func finishRangeEdgeDrag(_ edge: PlaybackRange.Edge, atX x: CGFloat, width: CGFloat) {
        guard let pvm = playerViewModel else { return }
        if didMoveRangeEdge {
            moveRangeEdge(edge, toX: x, width: width)
            pvm.commitPlaybackRange()
            if !isPlaying {
                pvm.refinePausedScrubFrame(toNormalized: (pvm.playbackRange ?? .full).position(of: edge))
            }
        } else {
            // A click on a bracket seeks like a click anywhere else on the bar.
            let pos = snapToMarker(max(0, min(1, x / width)), width: width)
            onSeek(pos)
            if !isPlaying {
                pvm.refinePausedScrubFrame(toNormalized: pos)
            }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                // Background
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.white.opacity(0.1))

                // Mini waveform silhouette
                if let data = waveformData, !data.isEmpty {
                    MiniWaveformShape(samples: data.samples)
                        .fill(Color.cyan.opacity(0.3))
                }

                // Sync range overlay (±10s around synced position)
                if let syncPos = syncedPosition, videoDuration > 0 {
                    let rangeWidth = 10.0 / videoDuration  // 10s as normalized
                    let left = max(0, syncPos - rangeWidth)
                    let right = min(1, syncPos + rangeWidth)
                    let rangeColor: Color = syncListening ? .red : syncOutsideRange ? .yellow : .green
                    Rectangle()
                        .fill(rangeColor.opacity(0.15))
                        .frame(width: geometry.size.width * (right - left))
                        .offset(x: geometry.size.width * left)
                    Rectangle()
                        .fill(rangeColor.opacity(0.5))
                        .frame(width: 1)
                        .offset(x: geometry.size.width * left)
                    Rectangle()
                        .fill(rangeColor.opacity(0.5))
                        .frame(width: 1)
                        .offset(x: geometry.size.width * right)
                }

                // Markers on overview bar
                if let pvm = playerViewModel {
                    ForEach(pvm.markers, id: \.self) { marker in
                        Rectangle()
                            .fill(Color.green)
                            .frame(width: 2, height: 14)
                            .offset(x: geometry.size.width * marker - 1)
                    }
                }

                // Cue marker on overview bar
                if let pvm = playerViewModel, let cue = pvm.cuePoint, pvm.durationSeconds > 0 {
                    let cueNorm = cue / pvm.durationSeconds
                    Rectangle()
                        .fill(Color.white)
                        .frame(width: 2, height: 14)
                        .offset(x: geometry.size.width * cueNorm - 1)
                }

                if let pvm = playerViewModel {
                    ForEach(0..<min(pvm.hotCues.count, HotCuePalette.slotCount), id: \.self) { index in
                        if let position = pvm.hotCues[index] {
                            Rectangle()
                                .fill(HotCuePalette.color(for: index))
                                .frame(width: 2, height: 14)
                                .offset(x: geometry.size.width * position - 1)
                        }
                    }
                }

                // Dim everything outside the playback range
                if let range = playerViewModel?.playbackRange {
                    Rectangle()
                        .fill(Color.black.opacity(0.55))
                        .frame(width: geometry.size.width * range.start)
                    Rectangle()
                        .fill(Color.black.opacity(0.55))
                        .frame(width: geometry.size.width * (1 - range.end))
                        .offset(x: geometry.size.width * range.end)
                }

                // Played region (from the in point)
                let playedStart = playerViewModel?.playbackRange?.start ?? 0
                PlaybackPositionReader(clock: clock, duration: videoDuration, override: draggedPosition) { position in
                    Rectangle()
                        .fill(Color.cyan.opacity(0.2))
                        .frame(width: max(0, geometry.size.width * (position - playedStart)))
                        .offset(x: geometry.size.width * playedStart)
                }

                // Playback range brackets; faint at the edges until moved
                if let range = editableRange {
                    let bracketColor = Color.white.opacity(playerViewModel?.playbackRange == nil ? 0.3 : 0.9)
                    PlaybackRangeBracket(edge: .start)
                        .fill(bracketColor)
                        .frame(width: Self.rangeBracketWidth, height: 14)
                        .offset(x: geometry.size.width * range.start)
                    PlaybackRangeBracket(edge: .end)
                        .fill(bracketColor)
                        .frame(width: Self.rangeBracketWidth, height: 14)
                        .offset(x: geometry.size.width * range.end - Self.rangeBracketWidth)
                }

                // Playhead
                PlaybackPositionReader(clock: clock, duration: videoDuration, override: draggedPosition) { position in
                    Rectangle()
                        .fill(Color.red)
                        .frame(width: 3, height: 14)
                        .cornerRadius(1)
                        .offset(x: geometry.size.width * position - 1.5)
                }

                // Right-click to toggle marker (wider remove radius for small overview bar).
                // On a moved range bracket, right-click resets that edge instead.
                RightClickOverlay { point in
                    if let pvm = playerViewModel, let range = pvm.playbackRange,
                       let edge = rangeEdge(near: point.x, width: geometry.size.width),
                       range.position(of: edge) != PlaybackRange.full.position(of: edge) {
                        pvm.resetPlaybackRangeEdge(edge)
                        return
                    }
                    let pos = max(0, min(1, point.x / geometry.size.width))
                    let pixelRadius: CGFloat = 6
                    let removeRadius = Double(pixelRadius / geometry.size.width)
                    playerViewModel?.toggleMarker(at: pos, removeRadius: removeRadius)
                }
            }
            // A bracket takes the drag even where the playhead rests on it
            // (stop parks the playhead at the in point), so the pointer shows
            // which drags move a bracket instead of seeking.
            .onContinuousHover { phase in
                var edge: PlaybackRange.Edge?
                if case .active(let location) = phase {
                    edge = rangeEdge(near: location.x, width: geometry.size.width)
                }
                if edge != hoveredRangeEdge { hoveredRangeEdge = edge }
            }
            .pointerStyle(hoveredRangeEdge != nil || isDraggingRangeEdge ? .columnResize : nil)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if dragTarget == nil || value.startLocation != dragStartLocation {
                            // A cancelled gesture never reaches onEnded; keep what it
                            // set and start this one fresh.
                            if isDraggingRangeEdge && didMoveRangeEdge {
                                playerViewModel?.commitPlaybackRange()
                            }
                            dragStartLocation = value.startLocation
                            didMoveRangeEdge = false
                            dragTarget = rangeEdge(near: value.startLocation.x, width: geometry.size.width)
                                .map(DragTarget.rangeEdge) ?? .seek
                        }
                        if case .rangeEdge(let edge) = dragTarget {
                            // Ignore jitter so a click on a bracket still seeks.
                            guard didMoveRangeEdge || abs(value.translation.width) >= 2 else { return }
                            didMoveRangeEdge = true
                            moveRangeEdge(edge, toX: value.location.x, width: geometry.size.width)
                            return
                        }
                        isDragging = true
                        let pos = seekPosition(atX: value.location.x, width: geometry.size.width)
                        dragPosition = pos
                        if isPlaying {
                            if !isPreviewSeeking {
                                isPreviewSeeking = true
                                playerViewModel?.beginPreviewSeek()
                            }
                            playerViewModel?.updatePreviewSeek(toNormalized: pos)
                        } else {
                            // Intentional cache-first scrub: update on every pointer movement.
                            // See the paused-scrub design contract in FFmpegInProcessPlayer.seek.
                            onSeek(pos)
                        }
                    }
                    .onEnded { value in
                        defer {
                            dragTarget = nil
                            dragStartLocation = nil
                            didMoveRangeEdge = false
                        }
                        if case .rangeEdge(let edge) = dragTarget {
                            finishRangeEdgeDrag(edge, atX: value.location.x, width: geometry.size.width)
                            return
                        }
                        let pos = seekPosition(atX: value.location.x, width: geometry.size.width)
                        dragPosition = pos
                        if isPreviewSeeking {
                            playerViewModel?.endPreviewSeek(toNormalized: pos)
                        } else {
                            // Keep immediate cached feedback. Refine only the image after release.
                            onSeek(pos)
                            if !isPlaying {
                                playerViewModel?.refinePausedScrubFrame(toNormalized: pos)
                            }
                        }
                        isPreviewSeeking = false
                        isDragging = false
                    }
            )
        }
        .frame(height: 14)
        .help("Drag the [ ] brackets to set where playback starts and ends. Right-click a bracket to reset it.")
        .overlay(
            ZStack {
                Color.black.opacity(0.85)
                HStack(spacing: 4) {
                    Text("Right-click")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                    Text("to add / remove markers")
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.6))
                }
                .foregroundColor(.white)
            }
            .cornerRadius(2)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeOut(duration: 0.35)) { showMarkerHint = false }
                UserDefaults.standard.set(true, forKey: Self.hintShownKey)
                NotificationCenter.default.post(name: .dismissWaveformHint, object: nil)
            }
            .opacity(showMarkerHint ? 1 : 0)
            .allowsHitTesting(showMarkerHint)
        )
        .onAppear {
            if !UserDefaults.standard.bool(forKey: Self.hintShownKey) {
                withAnimation(.easeIn(duration: 0.3)) { showMarkerHint = true }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showWaveformHint)) { _ in
            withAnimation(.easeIn(duration: 0.3)) { showMarkerHint = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dismissWaveformHint)) { _ in
            withAnimation(.easeOut(duration: 0.35)) { showMarkerHint = false }
        }
        .onChange(of: isPlaying) { _, playing in
            if !playing {
                commitPreviewSeekIfNeeded()
            }
        }
        .onDisappear {
            commitPreviewSeekIfNeeded()
        }
    }
}

/// "[" at the in point and "]" at the out point, opening toward the playable section.
private struct PlaybackRangeBracket: Shape {
    let edge: PlaybackRange.Edge

    func path(in rect: CGRect) -> Path {
        let thickness: CGFloat = 2
        let spineX = edge == .start ? rect.minX : rect.maxX - thickness
        var path = Path()
        path.addRect(CGRect(x: spineX, y: rect.minY, width: thickness, height: rect.height))
        path.addRect(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: thickness))
        path.addRect(CGRect(x: rect.minX, y: rect.maxY - thickness, width: rect.width, height: thickness))
        return path
    }
}

// MARK: - Views that move with playback time

/// Reads the playback position for one part of the overview bar, so only that
/// part is redrawn while time passes.
private struct PlaybackPositionReader<Content: View>: View {
    @ObservedObject var clock: PlaybackClock
    let duration: Double
    /// Shown instead of the clock while the user drags the playhead.
    let override: Double?
    @ViewBuilder let content: (Double) -> Content

    var body: some View {
        content(override ?? clock.normalizedPosition(duration: duration))
    }
}

// MARK: - Mini waveform for overview bar

struct MiniWaveformShape: Shape {
    let samples: [Float]

    func path(in rect: CGRect) -> Path {
        guard samples.count > 1 else { return Path() }

        // Downsample to at most the pixel width — more points are invisible
        let maxPoints = max(2, Int(rect.width))
        let step = max(1, samples.count / maxPoints)
        let pointCount = (samples.count + step - 1) / step

        var path = Path()
        let baseY = rect.maxY
        let stepWidth = rect.width / CGFloat(pointCount - 1)

        path.move(to: CGPoint(x: 0, y: baseY))
        for i in 0..<pointCount {
            let sampleIdx = i * step
            // Take peak value within the bucket for accurate silhouette
            let bucketEnd = min(sampleIdx + step, samples.count)
            var peak: Float = samples[sampleIdx]
            for j in (sampleIdx + 1)..<bucketEnd {
                if samples[j] > peak { peak = samples[j] }
            }
            let x = CGFloat(i) * stepWidth
            let amplitude = CGFloat(peak) * rect.height
            path.addLine(to: CGPoint(x: x, y: baseY - amplitude))
        }
        path.addLine(to: CGPoint(x: rect.maxX, y: baseY))
        path.closeSubpath()

        return path
    }
}
