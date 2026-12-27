import AppKit
import Combine

/// The thin whole-track bar under the waveform: a waveform silhouette, markers, cue and hot
/// cues, the playback range with its brackets, the Auto Sync window and the playhead. The marks'
/// triangles and numbered squares stand on its top edge, half in the gap above the bar.
///
/// Playback time only moves the played region and the playhead, which are layers; the rest is
/// drawn again only when what it shows changes.
final class DeckOverviewBarView: NSView {
    static let height: CGFloat = 14
    /// How far the marks reach above the bar, into the gap its row leaves there.
    static let marksOverhang: CGFloat = 5
    static let hotCueSide: CGFloat = 9
    /// Pointer distance at which a range bracket takes a drag instead of seeking.
    private static let rangeBracketHitWidth: CGFloat = 6
    private static let rangeBracketWidth: CGFloat = 6
    private static let hintShownKey = DeckTutorialState.shownKey

    private let player: PlayerViewModel
    /// Nil for a mini deck, which has no Auto Sync.
    private let sync: SyncViewModel?
    private var waveform: WaveformData?
    private var subscriptions: Set<AnyCancellable> = []
    private var needsReconcile = false

    /// What the drawn part of the bar shows.
    struct Content: Equatable {
        enum SyncKind: Equatable { case listening, outsideRange, locked }
        struct SyncWindow: Equatable {
            var left: Double
            var right: Double
            var kind: SyncKind
        }

        var samples: [Float] = []
        var syncWindow: SyncWindow?
        var markers: [Double] = []
        var cue: Double?
        var hotCues: [Double?] = []
        var range: PlaybackRange?
    }

    private(set) var content = Content()
    /// Counts changes to what is drawn; each one redraws the bar.
    private(set) var contentRevision = 0
    /// The range whose brackets are shown; nil when the timeline cannot be edited.
    private(set) var editableRange: PlaybackRange?

    // From the bottom: the bar, the played region, the marks' lines, the brackets and the
    // playhead, and the marks' heads. A bracket or the playhead shows on a mark it rests on,
    // and the mark stays readable.
    private let playedView = DeckLayerHostView()
    private let linesView = DeckOverviewMarksView()
    private let playheadView = DeckLayerHostView()
    private let headsView = DeckOverviewMarksView()
    private let playedLayer = CALayer()
    private let bracketsLayer = CAShapeLayer()
    private let playheadLayer = CALayer()
    private let hint = DeckHintOverlayView(cornerRadius: 2, opacity: 0.85)

    private var silhouette: (samples: [Float], size: NSSize, path: CGPath)?

    // Drag state, as the SwiftUI gesture kept it.
    private enum DragTarget: Equatable {
        case seek
        case rangeEdge(PlaybackRange.Edge)
    }
    private var dragTarget: DragTarget?
    private var dragStartX: CGFloat = 0
    private var didMoveRangeEdge = false
    /// The press jumped with the beat, and has not moved since.
    private var jumpedInStep = false
    /// Whose range a bracket drag moves.
    private var dragRangeOwner: PlayerViewModel.PlaybackRangeOwner?
    private(set) var dragPosition: Double?
    private var isPreviewSeeking = false
    private var hoveredRangeEdge: PlaybackRange.Edge?
    private var trackingArea: NSTrackingArea?

    /// Off on a mini deck: its first-use hint belongs to the deck's tutorial, which a mini deck
    /// would end for the deck's other controls.
    private let showsHint: Bool

    init(player: PlayerViewModel, sync: SyncViewModel?, waveform: AnyPublisher<WaveformData?, Never>,
         showsHint: Bool = true) {
        self.showsHint = showsHint
        self.player = player
        self.sync = sync
        super.init(frame: NSRect(x: 0, y: 0, width: 100, height: Self.height))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        toolTip = "Drag the [ ] brackets to set where playback starts and ends. Right-click a bracket to reset it."

        // What was played is dark, so what is left stands out.
        playedLayer.backgroundColor = NSColor(srgbRed: 0.03, green: 0.03, blue: 0.05, alpha: 0.55).cgColor
        playheadLayer.backgroundColor = NSColor.systemRed.cgColor
        playheadLayer.cornerRadius = 1
        for layer in [playedLayer, bracketsLayer, playheadLayer] {
            layer.actions = ["position": NSNull(), "bounds": NSNull(), "path": NSNull(),
                             "fillColor": NSNull(), "hidden": NSNull(), "frame": NSNull()]
            (layer === playedLayer ? playedView : playheadView).layer?.addSublayer(layer)
        }
        linesView.onDraw = { [weak self] in self?.drawLines() }
        headsView.onDraw = { [weak self] in self?.drawHeads() }
        for view in [playedView, linesView, playheadView, headsView] { addSubview(view) }

        hint.setContent(DeckHintOverlayView.inlineText([
            ("Right-click", .monospacedSystemFont(ofSize: 10, weight: .bold), .white),
            ("to add / remove markers", .systemFont(ofSize: 10), .white.withAlphaComponent(0.6)),
        ]))
        hint.onClick = { [weak self] in self?.dismissHint() }
        addSubview(hint)
        hint.setShown(showsHint && !UserDefaults.standard.bool(forKey: Self.hintShownKey), animated: false)

        subscribe(waveform: waveform)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }

    // MARK: Model

    private func subscribe(waveform: AnyPublisher<WaveformData?, Never>) {
        let changed: (Any) -> Void = { [weak self] _ in self?.setNeedsReconcile() }
        waveform.sink { [weak self] data in
            self?.waveform = data
            self?.setNeedsReconcile()
        }.store(in: &subscriptions)
        player.$markers.sink(receiveValue: changed).store(in: &subscriptions)
        player.$hotCues.sink(receiveValue: changed).store(in: &subscriptions)
        player.$cuePoint.sink(receiveValue: changed).store(in: &subscriptions)
        player.$durationSeconds.sink(receiveValue: changed).store(in: &subscriptions)
        player.$playbackRange.sink(receiveValue: changed).store(in: &subscriptions)
        // What `canEditPlaybackRange` reads.
        player.$isVideoLoaded.sink(receiveValue: changed).store(in: &subscriptions)
        player.$isStillImage.sink(receiveValue: changed).store(in: &subscriptions)
        player.$syphonInputActive.sink(receiveValue: changed).store(in: &subscriptions)
        player.$browserInputActive.sink(receiveValue: changed).store(in: &subscriptions)
        player.$browserVideoLinked.sink(receiveValue: changed).store(in: &subscriptions)
        player.$browserVideoSeekable.sink(receiveValue: changed).store(in: &subscriptions)
        if let sync {
            sync.$state.sink(receiveValue: changed).store(in: &subscriptions)
            sync.$syncedPositionSeconds.sink(receiveValue: changed).store(in: &subscriptions)
        }
        player.$playbackState.sink { [weak self] state in
            // A pause ends a preview seek the drag started.
            if state != .playing { self?.commitPreviewSeekIfNeeded() }
        }.store(in: &subscriptions)
        player.playbackClock.changes.sink { [weak self] in self?.updateMovingLayers() }.store(in: &subscriptions)

        let center = NotificationCenter.default
        center.publisher(for: .showWaveformHint).sink { [weak self] _ in
            guard let self, self.showsHint else { return }
            self.hint.setShown(true, animated: true)
        }.store(in: &subscriptions)
        center.publisher(for: .dismissWaveformHint).sink { [weak self] _ in
            self?.hint.setShown(false, animated: true)
        }.store(in: &subscriptions)
    }

    /// `@Published` sends before the value is stored, so the bar reads it on the next turn.
    private func setNeedsReconcile() {
        guard !needsReconcile else { return }
        needsReconcile = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsReconcile else { return }
            self.reconcile()
        }
    }

    func reconcile() {
        needsReconcile = false
        var next = Content()
        if let waveform, !waveform.isEmpty { next.samples = waveform.samples }
        let duration = player.durationSeconds
        if let sync, let seconds = sync.syncedPositionSeconds, duration > 0 {
            // Audio past the end shows at the end of the bar.
            let position = min(1, seconds / duration)
            let width = 10.0 / duration
            let kind: Content.SyncKind = sync.isListening || sync.isResyncing ? .listening
                : sync.isOutsideRange ? .outsideRange : .locked
            next.syncWindow = .init(left: max(0, position - width), right: min(1, position + width), kind: kind)
        }
        next.markers = player.markers
        if let cue = player.cuePoint, duration > 0 { next.cue = cue / duration }
        next.hotCues = Array(player.hotCues.prefix(HotCuePalette.slotCount))
        next.range = player.playbackRange
        if next != content {
            content = next
            contentRevision += 1
            redraw()
        }
        let editable = player.canEditPlaybackRange ? (player.playbackRange ?? .full) : nil
        if editable != editableRange || bracketsLayer.path == nil {
            editableRange = editable
            updateBrackets()
        }
        updateMovingLayers()
    }

    // MARK: Drawing

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed {
            needsLayout = true
            redraw()
        }
    }

    private func redraw() {
        needsDisplay = true
        linesView.needsDisplay = true
        headsView.needsDisplay = true
    }

    override func layout() {
        super.layout()
        playedView.frame = bounds
        playheadView.frame = bounds
        for view in [linesView, headsView] {
            view.frame = NSRect(x: -Self.hotCueSide, y: -Self.marksOverhang,
                                width: bounds.width + Self.hotCueSide * 2, height: bounds.height + Self.marksOverhang)
            // Drawn in the bar's coordinates.
            view.bounds.origin = view.frame.origin
        }
        hint.frame = bounds
        updateBrackets()
        updateMovingLayers()
    }

    override func draw(_ dirtyRect: NSRect) {
        let width = bounds.width
        let height = bounds.height
        // Without a waveform to see (a mini deck, a web video, a silent track) the bar itself
        // shows what is left to play, so it is bright enough to tell from the played part.
        let showsSilhouette = content.samples.contains { $0 > 0.02 }
        NSColor.white.withAlphaComponent(showsSilhouette ? 0.07 : 0.2).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 2, yRadius: 2).fill()

        if content.samples.count > 1, let context = NSGraphicsContext.current?.cgContext {
            context.addPath(silhouettePath(content.samples, size: bounds.size))
            context.setFillColor(NSColor.systemCyan.withAlphaComponent(0.62).cgColor)
            context.fillPath()
        }

        // Dim the waveform outside the playback range; the marks there stay bright.
        if let range = content.range {
            NSColor.black.withAlphaComponent(0.6).setFill()
            NSRect(x: 0, y: 0, width: width * range.start, height: height).fill()
            NSRect(x: width * range.end, y: 0, width: width * (1 - range.end), height: height).fill()
        }
    }

    /// The marks in the order they are drawn: markers, the cue, then the hot cues with the
    /// first slot on top. `slot` is nil for a triangle.
    private var marks: [(position: Double, color: NSColor, slot: Int?)] {
        content.markers.map { ($0, .systemGreen, nil) }
            + (content.cue.map { [($0, .white, nil)] } ?? [])
            + content.hotCues.enumerated().reversed().compactMap { slot, position in
                position.map { ($0, HotCuePalette.nsColor(for: slot), slot) }
            }
    }

    /// The Auto Sync window, and each mark's line down the bar at its exact position.
    private func drawLines() {
        let width = bounds.width
        let height = bounds.height
        if let window = content.syncWindow {
            let color: NSColor = switch window.kind {
            case .listening: .systemRed
            case .outsideRange: .systemYellow
            case .locked: .systemGreen
            }
            color.withAlphaComponent(0.15).setFill()
            NSRect(x: width * window.left, y: 0, width: width * (window.right - window.left), height: height).fill()
            color.withAlphaComponent(0.5).setFill()
            NSRect(x: width * window.left, y: 0, width: 1, height: height).fill()
            NSRect(x: width * window.right, y: 0, width: 1, height: height).fill()
        }

        for mark in marks {
            let x = width * mark.position
            NSColor.black.withAlphaComponent(0.55).setFill()
            NSRect(x: x - 1.25, y: 0, width: 2.5, height: height).fill()
            mark.color.setFill()
            NSRect(x: x - 0.5, y: 0, width: 1, height: height).fill()
        }
    }

    /// A hot cue's numbered square, and the cue's and markers' triangles.
    private func drawHeads() {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        for mark in marks {
            let x = bounds.width * mark.position
            guard let slot = mark.slot else {
                let triangle = CGMutablePath()
                triangle.addLines(between: [CGPoint(x: x - 4, y: -4), CGPoint(x: x + 4, y: -4), CGPoint(x: x, y: 1.5)])
                triangle.closeSubpath()
                context.addPath(triangle)
                context.setLineWidth(1.5)
                context.setLineJoin(.round)
                context.setStrokeColor(CGColor(gray: 0, alpha: 0.85))
                context.strokePath()
                context.addPath(triangle)
                context.setFillColor(mark.color.cgColor)
                context.fillPath()
                continue
            }
            let side = Self.hotCueSide
            let square = CGRect(x: x - side / 2, y: 0.75 - Self.marksOverhang, width: side, height: side)
            NSColor.black.withAlphaComponent(0.8).setFill()
            NSBezierPath(roundedRect: square.insetBy(dx: -0.75, dy: -0.75), xRadius: 2, yRadius: 2).fill()
            mark.color.setFill()
            NSBezierPath(roundedRect: square, xRadius: 1.5, yRadius: 1.5).fill()
            context.addPath(HotCueBadge.digitPath(slot: slot, in: square, flipped: true))
            context.setFillColor(HotCueBadge.digitColor.cgColor)
            context.fillPath()
        }
    }

    /// The waveform's peaks at no more points than the bar has pixels, a point short of the top.
    private func silhouettePath(_ samples: [Float], size: NSSize) -> CGPath {
        if let silhouette, silhouette.size == size, silhouette.samples == samples { return silhouette.path }
        let path = CGMutablePath()
        let maxPoints = max(2, Int(size.width))
        let step = max(1, samples.count / maxPoints)
        let pointCount = (samples.count + step - 1) / step
        let stepWidth = size.width / CGFloat(pointCount - 1)
        path.move(to: CGPoint(x: 0, y: size.height))
        for index in 0..<pointCount {
            let start = index * step
            let end = min(start + step, samples.count)
            var peak = samples[start]
            for sample in samples[(start + 1)..<end] where sample > peak { peak = sample }
            path.addLine(to: CGPoint(x: CGFloat(index) * stepWidth, y: size.height - CGFloat(peak) * (size.height - 1)))
        }
        path.addLine(to: CGPoint(x: size.width, y: size.height))
        path.closeSubpath()
        silhouette = (samples, size, path)
        return path
    }

    private func updateBrackets() {
        guard let range = editableRange, bounds.width > 0 else {
            bracketsLayer.path = CGMutablePath()
            return
        }
        let width = bounds.width
        let height = bounds.height
        let path = CGMutablePath()
        func bracket(_ edge: PlaybackRange.Edge, x: CGFloat) {
            // "[" at the in point and "]" at the out point, opening toward the playable section.
            let rect = CGRect(x: x, y: 0, width: Self.rangeBracketWidth, height: height)
            let thickness: CGFloat = 2
            let spineX = edge == .start ? rect.minX : rect.maxX - thickness
            path.addRect(CGRect(x: spineX, y: rect.minY, width: thickness, height: rect.height))
            path.addRect(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: thickness))
            path.addRect(CGRect(x: rect.minX, y: rect.maxY - thickness, width: rect.width, height: thickness))
        }
        bracket(.start, x: width * range.start)
        bracket(.end, x: width * range.end - Self.rangeBracketWidth)
        bracketsLayer.path = path
        // Faint at the edges until moved.
        bracketsLayer.fillColor = NSColor.white.withAlphaComponent(player.playbackRange == nil ? 0.3 : 0.9).cgColor
    }

    /// The played region and the playhead, at the dragged position while seeking.
    private(set) var shownPosition: Double = 0

    func updateMovingLayers() {
        let position = dragPosition ?? player.playbackClock.normalizedPosition(duration: player.durationSeconds)
        shownPosition = position
        let width = bounds.width
        let height = bounds.height
        let playedStart = player.playbackRange?.start ?? 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playedLayer.frame = CGRect(x: width * playedStart, y: 0,
                                   width: max(0, width * (position - playedStart)), height: height)
        playheadLayer.frame = CGRect(x: width * position - 1, y: 0, width: 2, height: height)
        CATransaction.commit()
    }

    // MARK: Hint

    private func dismissHint() {
        hint.setShown(false, animated: true)
        UserDefaults.standard.set(true, forKey: Self.hintShownKey)
        NotificationCenter.default.post(name: .dismissWaveformHint, object: nil)
    }

    // MARK: Mouse

    private func snapToMarker(_ position: Double) -> Double {
        guard AppSettings.shared.markerMagnetic, bounds.width > 0 else { return position }
        let threshold = Double(6 / bounds.width)
        var closest = position
        var closestDistance = Double.greatestFiniteMagnitude
        for marker in player.markers + player.hotCues.compactMap({ $0 }) {
            let distance = abs(marker - position)
            if distance < closestDistance {
                closestDistance = distance
                closest = marker
            }
        }
        if let cue = player.cuePoint, player.durationSeconds > 0 {
            let cuePosition = cue / player.durationSeconds
            if abs(cuePosition - position) < closestDistance {
                closestDistance = abs(cuePosition - position)
                closest = cuePosition
            }
        }
        return closestDistance < threshold ? closest : position
    }

    private func position(atX x: CGFloat) -> Double {
        bounds.width > 0 ? max(0, min(1, Double(x / bounds.width))) : 0
    }

    /// The snapped seek target under `x`, kept inside the playback range so the playhead is
    /// drawn where playback actually lands.
    private func seekPosition(atX x: CGFloat) -> Double {
        player.clampedToPlaybackRange(snapToMarker(position(atX: x)))
    }

    /// The range bracket under `x`, preferring the side of the range it is on.
    func rangeEdge(near x: CGFloat) -> PlaybackRange.Edge? {
        guard let range = editableRange, bounds.width > 0 else { return nil }
        let startX = bounds.width * range.start
        let endX = bounds.width * range.end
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

    private var isPlaying: Bool { player.playbackState == .playing }

    override func mouseDown(with event: NSEvent) {
        beginDrag(atX: convert(event.locationInWindow, from: nil).x)
    }

    override func mouseDragged(with event: NSEvent) {
        continueDrag(toX: convert(event.locationInWindow, from: nil).x)
    }

    override func mouseUp(with event: NSEvent) {
        endDrag(atX: convert(event.locationInWindow, from: nil).x)
    }

    func beginDrag(atX x: CGFloat) {
        // A drag whose mouse-up never came keeps what it set.
        dropRangeDragOfAnotherFile()
        if case .rangeEdge = dragTarget, didMoveRangeEdge { player.commitPlaybackRange() }
        dragStartX = x
        dragRangeOwner = player.playbackRangeOwner
        didMoveRangeEdge = false
        dragTarget = rangeEdge(near: x).map(DragTarget.rangeEdge) ?? .seek
        updateCursor()
        // With the beat, the press has jumped for good: held without moving, the deck plays on.
        jumpedInStep = dragTarget == .seek && player.jumpInStep(toNormalized: seekPosition(atX: x))
        if jumpedInStep { return updateMovingLayers() }
        continueDrag(toX: x)
    }

    func continueDrag(toX x: CGFloat) {
        dropRangeDragOfAnotherFile()
        guard let dragTarget else { return }
        if case .rangeEdge(let edge) = dragTarget {
            // Ignore jitter so a click on a bracket still seeks.
            guard didMoveRangeEdge || abs(x - dragStartX) >= 2 else { return }
            didMoveRangeEdge = true
            moveRangeEdge(edge, toX: x)
            return
        }
        if jumpedInStep {
            guard abs(x - dragStartX) >= 2 else { return }
            jumpedInStep = false
        }
        let position = seekPosition(atX: x)
        dragPosition = position
        if isPlaying {
            if !isPreviewSeeking {
                isPreviewSeeking = true
                player.beginPreviewSeek()
            }
            player.updatePreviewSeek(toNormalized: position)
        } else {
            // Intentional cache-first scrub: update on every pointer movement.
            // See the paused-scrub design contract in FFmpegInProcessPlayer.seek.
            player.seek(toNormalized: position)
        }
        updateMovingLayers()
    }

    func endDrag(atX x: CGFloat) {
        dropRangeDragOfAnotherFile()
        guard let target = dragTarget else { return }
        defer {
            dragTarget = nil
            didMoveRangeEdge = false
            jumpedInStep = false
            updateCursor()
        }
        if case .rangeEdge(let edge) = target {
            finishRangeEdgeDrag(edge, atX: x)
            return
        }
        if jumpedInStep, abs(x - dragStartX) < 2 { return }
        let position = seekPosition(atX: x)
        if isPreviewSeeking {
            player.endPreviewSeek(toNormalized: position)
        } else {
            // Keep immediate cached feedback. Refine only the image after release.
            player.jump(toNormalized: position)
            if !isPlaying { player.refinePausedScrubFrame(toNormalized: position) }
        }
        isPreviewSeeking = false
        dragPosition = nil
        updateMovingLayers()
    }

    /// A cue or MIDI can load another file while a bracket is held; that file keeps its own range.
    private func dropRangeDragOfAnotherFile() {
        guard case .rangeEdge = dragTarget, dragRangeOwner != player.playbackRangeOwner else { return }
        dragTarget = nil
        didMoveRangeEdge = false
        updateCursor()
    }

    private func moveRangeEdge(_ edge: PlaybackRange.Edge, toX x: CGFloat) {
        let pointed = position(atX: x), snapped = snapToMarker(pointed)
        player.setPlaybackRangeEdge(edge, to: snapped == pointed ? player.positionOnBeat(pointed, for: edge) : snapped,
                                    persist: false)
        // Paused: show the frame at the edge being placed.
        let edgePosition = (player.playbackRange ?? .full).position(of: edge)
        if !isPlaying, abs(player.normalizedPosition - edgePosition) > 1e-6 {
            player.seek(toNormalized: edgePosition)
        }
    }

    private func finishRangeEdgeDrag(_ edge: PlaybackRange.Edge, atX x: CGFloat) {
        if didMoveRangeEdge {
            moveRangeEdge(edge, toX: x)
            player.commitPlaybackRange()
            if !isPlaying {
                player.refinePausedScrubFrame(toNormalized: (player.playbackRange ?? .full).position(of: edge))
            }
        } else {
            // A click on a bracket seeks like a click anywhere else on the bar.
            let position = snapToMarker(position(atX: x))
            player.jump(toNormalized: position)
            if !isPlaying { player.refinePausedScrubFrame(toNormalized: position) }
        }
    }

    /// Ends a preview seek when playback stops or the bar goes away. A drag still in progress
    /// carries on as a paused scrub, as the SwiftUI gesture did.
    private func commitPreviewSeekIfNeeded() {
        guard isPreviewSeeking else { return }
        player.commitPreviewSeek()
        isPreviewSeeking = false
        dragPosition = nil
        updateMovingLayers()
    }

    /// Right-click toggles a marker; on a moved range bracket it resets that edge instead.
    override func rightMouseDown(with event: NSEvent) {
        rightClick(atX: convert(event.locationInWindow, from: nil).x)
    }

    func rightClick(atX x: CGFloat) {
        guard bounds.width > 0 else { return }
        if let range = player.playbackRange, let edge = rangeEdge(near: x),
           range.position(of: edge) != PlaybackRange.full.position(of: edge) {
            player.resetPlaybackRangeEdge(edge)
            return
        }
        player.toggleMarker(at: position(atX: x), removeRadius: Double(6 / bounds.width))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window == nil else { return }
        commitPreviewSeekIfNeeded()
        // The deck keeps the bar while a still image shows, and the bar never hears the
        // pointer leave or a drag's mouse-up once it is out of the window. A new SwiftUI bar
        // started without them.
        var hadRangeCursor = hoveredRangeEdge != nil
        if case .rangeEdge = dragTarget { hadRangeCursor = true }
        dragTarget = nil
        didMoveRangeEdge = false
        hoveredRangeEdge = nil
        if dragPosition != nil {
            dragPosition = nil
            updateMovingLayers()
        }
        if hadRangeCursor { NSCursor.arrow.set() }
    }

    // MARK: Cursor

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate,
                                            .activeInActiveApp, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let edge = rangeEdge(near: convert(event.locationInWindow, from: nil).x)
        if edge != hoveredRangeEdge {
            hoveredRangeEdge = edge
            updateCursor()
        }
    }

    override func mouseExited(with event: NSEvent) {
        hoveredRangeEdge = nil
        updateCursor()
    }

    override func cursorUpdate(with event: NSEvent) { updateCursor() }

    /// A bracket takes the drag even where the playhead rests on it (stop parks the playhead at
    /// the in point), so the pointer shows which drags move a bracket instead of seeking.
    private func updateCursor() {
        var isRangeDrag = false
        if case .rangeEdge = dragTarget { isRangeDrag = true }
        guard hint.isHidden else { return }
        (hoveredRangeEdge != nil || isRangeDrag ? NSCursor.resizeLeftRight : NSCursor.arrow).set()
    }
}

/// Draws part of the overview bar's marks over it, and never takes the mouse: the overhang above
/// the bar is no part of it to click.
private final class DeckOverviewMarksView: NSView {
    var onDraw: () -> Void = {}

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { onDraw() }
}

/// A view that only hosts layers and never takes the mouse.
final class DeckLayerHostView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The first-use hint drawn over a deck control: a dark panel that fades out when clicked.
final class DeckHintOverlayView: NSView {
    var onClick: () -> Void = {}
    var onRightClick: () -> Void = {}
    private let fill: NSColor
    private let radius: CGFloat
    private var content: NSView?

    init(cornerRadius: CGFloat, opacity: CGFloat) {
        radius = cornerRadius
        fill = NSColor.black.withAlphaComponent(opacity)
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    func setContent(_ view: NSView) {
        content?.removeFromSuperview()
        content = view
        addSubview(view)
        needsLayout = true
    }

    /// Fades in or out; hidden, it takes no clicks.
    func setShown(_ shown: Bool, animated: Bool) {
        if shown {
            guard isHidden || alphaValue < 1 else { return }
            isHidden = false
            if animated {
                alphaValue = 0
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.3
                    context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                    animator().alphaValue = 1
                }
            } else {
                alphaValue = 1
            }
        } else {
            guard !isHidden else { return }
            guard animated else {
                isHidden = true
                return
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.35
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                animator().alphaValue = 0
            } completionHandler: { [weak self] in
                guard let self, self.alphaValue == 0 else { return }
                self.isHidden = true
            }
        }
    }

    var isShown: Bool { !isHidden && alphaValue > 0 }

    override func layout() {
        super.layout()
        guard let content else { return }
        if content is DeckHintColumnsView {
            content.frame = bounds
        } else {
            var size = content.fittingSize
            // The Dual Deck window's minimal view has less room; the text ends in an ellipsis there.
            size.width = min(size.width, max(0, bounds.width - 4))
            content.frame = NSRect(x: ((bounds.width - size.width) / 2).rounded(),
                                   y: ((bounds.height - size.height) / 2).rounded(),
                                   width: size.width, height: size.height)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        fill.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0, frame.contains(point) else { return nil }
        return self
    }

    /// Where the press started; nil once it moved too far to be a tap.
    private var pressLocation: NSPoint?

    override func mouseDown(with event: NSEvent) {
        pressLocation = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = pressLocation else { return }
        let point = convert(event.locationInWindow, from: nil)
        if hypot(point.x - start.x, point.y - start.y) > 4 { pressLocation = nil }
    }

    /// Like a tap: a press released inside the hint without dragging dismisses it.
    override func mouseUp(with event: NSEvent) {
        defer { pressLocation = nil }
        guard pressLocation != nil, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick()
    }

    // The hint covers the controls under it, right-clicks included.
    override func rightMouseDown(with event: NSEvent) { onRightClick() }

    /// Text runs side by side, 4 points apart.
    static func inlineText(_ runs: [(String, NSFont, NSColor)]) -> NSView {
        let text = NSMutableAttributedString()
        for (run, font, color) in runs {
            if text.length > 0 {
                text.append(NSAttributedString(string: " ", attributes: [.font: NSFont.systemFont(ofSize: 10), .kern: 1]))
            }
            text.append(NSAttributedString(string: run, attributes: [.font: font, .foregroundColor: color]))
        }
        // A label goes by its text's own line breaks.
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
        let label = NSTextField(labelWithAttributedString: text)
        return label
    }
}

/// Columns of hint text, each centered, divided by thin lines. Lines wrap to their column.
final class DeckHintColumnsView: NSView {
    struct Column {
        let labels: [NSTextField]
        let spacing: CGFloat
    }

    let columns: [Column]
    private let dividers: [NSView]

    init(columns: [Column]) {
        self.columns = columns
        dividers = (0..<max(0, columns.count - 1)).map { _ in
            let line = NSView()
            line.wantsLayer = true
            line.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.15).cgColor
            return line
        }
        super.init(frame: .zero)
        columns.flatMap(\.labels).forEach(addSubview)
        dividers.forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let columnWidth = max(0, (bounds.width - CGFloat(dividers.count)) / CGFloat(max(1, columns.count)))
        var x: CGFloat = 0
        for (index, column) in columns.enumerated() {
            let sizes = Self.fit(column, width: columnWidth, height: bounds.height)
            let totalHeight = sizes.map(\.height).reduce(0, +) + column.spacing * CGFloat(max(0, sizes.count - 1))
            var y = ((bounds.height - totalHeight) / 2).rounded()
            for (label, size) in zip(column.labels, sizes) {
                label.frame = NSRect(x: (x + (columnWidth - size.width) / 2).rounded(), y: y,
                                     width: size.width, height: size.height)
                y += size.height + column.spacing
            }
            x += columnWidth
            if index < dividers.count {
                dividers[index].frame = NSRect(x: x, y: 0, width: 1, height: bounds.height)
                x += 1
            }
        }
    }

    /// Sizes a column's labels the way a SwiftUI `VStack` of `Text` does: every label gets one
    /// line, and a label wraps onto more lines only while the height left over allows. The last
    /// line that fits ends with an ellipsis.
    private static func fit(_ column: Column, width: CGFloat, height: CGFloat) -> [NSSize] {
        func size(_ label: NSTextField, lines: Int) -> NSSize {
            if label.maximumNumberOfLines != lines { label.maximumNumberOfLines = lines }
            // One line cuts mid-word with an ellipsis, as SwiftUI does; more lines wrap by word.
            let mode: NSLineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
            if label.lineBreakMode != mode { label.lineBreakMode = mode }
            // A label's frame is 2 points wider than its text on each side; the text gets the
            // whole column, as in SwiftUI.
            let frameWidth = width + 4
            let size = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: frameWidth,
                                                              height: .greatestFiniteMagnitude)) ?? .zero
            return NSSize(width: min(ceil(size.width), frameWidth), height: ceil(size.height))
        }
        var sizes = column.labels.map { size($0, lines: 1) }
        var remaining = height - column.spacing * CGFloat(max(0, sizes.count - 1)) - sizes.map(\.height).reduce(0, +)
        for (index, label) in column.labels.enumerated() {
            var lines = 1
            while true {
                let taller = size(label, lines: lines + 1)
                let extra = taller.height - sizes[index].height
                guard extra > 0, extra <= remaining else { break }
                remaining -= extra
                sizes[index] = taller
                lines += 1
            }
            if label.maximumNumberOfLines != lines { _ = size(label, lines: lines) }
        }
        return sizes
    }

    /// Lines stacked and centered, each wrapping to the column like SwiftUI `Text`.
    static func column(_ lines: [(String, NSFont, NSColor)], spacing: CGFloat) -> Column {
        Column(labels: lines.map { text, font, color in
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = font
            label.textColor = color
            // SwiftUI lines up wrapped lines on the leading edge and centers the block.
            label.alignment = .left
            label.cell?.truncatesLastVisibleLine = true
            return label
        }, spacing: spacing)
    }
}
