import AppKit
import CoreText
import Metal
import QuartzCore

/// Where the beat is, for one frame: bar : beat : 16th, the lit cell of four bars, and how far
/// through the beat.
struct BeatClockBeatState: Equatable {
    let position: String
    /// 0..<16: the beat within four bars.
    let cell: Int
    /// 0..<1.
    let fraction: Double

    init(beats: Double) {
        // Far past any track or session, still a whole number of beats an Int holds.
        let beats = beats.isFinite ? min(max(beats, -1e12), 1e12) : 0
        let whole = beats.rounded(.down)
        let beat = Int(whole)
        fraction = beats - whole
        let bar = Int((whole / 4).rounded(.down)) + 1
        let beatInBar = ((beat % 4) + 4) % 4 + 1
        let sixteenth = min(4, Int(fraction * 4) + 1)
        position = "\(bar) : \(beatInBar) : \(sixteenth)"
        cell = ((beat % 16) + 16) % 16
    }

    /// Whether a frame showing `drawn` already shows this: the pie moves in steps of about two
    /// degrees, as finer ones would redraw it on every frame for nothing.
    func looksLike(_ drawn: BeatClockBeatState) -> Bool {
        position == drawn.position && cell == drawn.cell
            && fraction >= drawn.fraction && fraction - drawn.fraction <= 0.005
    }
}

/// The BPM Clock's beat: the position over four bars of cells, and the beat's phase beside them.
/// It draws on a display-link queue into a Metal layer that measures when its frames reach the
/// screen (`PresentationLatency`), so a beat lights when it is heard. The main thread only places
/// it and starts and stops it.
@MainActor
final class BeatClockBeatView: NSView, NSViewToolTipOwner {
    /// Where its parts go, in its own flipped points.
    struct Layout: Equatable, Sendable {
        /// The position's text: right-aligned in it, on `positionBaseline`.
        var position: CGRect = .zero
        var positionBaseline: CGFloat = 0
        var cells: CGRect = .zero
        var pie: CGRect = .zero
    }

    static let positionFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

    var parts = Layout() {
        didSet {
            guard parts != oldValue else { return }
            renderer.setLayout(parts)
            removeAllToolTips()
            for rect in [parts.position, parts.cells, parts.pie] { addToolTip(rect, owner: self, userData: nil) }
        }
    }

    private let metalLayer = CAMetalLayer()
    private let renderer: BeatClockBeatRenderer
    private var isRunning = false

    init(clock: BeatClock) {
        renderer = BeatClockBeatRenderer(clock: clock, layer: metalLayer, font: Self.positionFont)
        super.init(frame: .zero)
        metalLayer.device = renderer.device
        metalLayer.pixelFormat = .bgra8Unorm
        // Each frame is copied in, not rendered.
        metalLayer.framebufferOnly = false
        metalLayer.isOpaque = false
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func makeBackingLayer() -> CALayer { metalLayer }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        renderer.setScale(scale)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { setRunning(false) }
    }

    /// Draws while running: the BPM Clock runs it while it shows.
    func setRunning(_ running: Bool) {
        guard running != isRunning, !running || window != nil else { return }
        isRunning = running
        if running {
            renderer.start(view: self)
        } else {
            renderer.stop()
        }
    }

    nonisolated func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
                          userData data: UnsafeMutableRawPointer?) -> String {
        MainActor.assumeIsolated {
            if parts.pie.contains(point) { return "Beat phase" }
            if parts.cells.contains(point) { return "Four bars: the current beat" }
            return "Bar : Beat : 16th"
        }
    }
}

/// Draws the beat on the display link's queue: the frame is drawn with Core Graphics into a
/// buffer, then copied into the layer's drawable. Only a frame that changes is drawn.
final class BeatClockBeatRenderer: @unchecked Sendable {
    let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let clock: BeatClock
    private let layer: CAMetalLayer
    private let latency = PresentationLatency(name: "BPM Clock")
    private let font: CTFont
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private let colors: Colors

    private struct Colors {
        let position: CGColor
        let current: CGColor
        let currentDownbeat: CGColor
        let passed: CGColor
        let coming: CGColor
        let comingDownbeat: CGColor
        let pieFill: CGColor
        let pieEdge: CGColor
        let wedge: CGColor
    }

    private let lock = NSLock()
    // Under the lock.
    private var layout = BeatClockBeatView.Layout()
    private var scale: CGFloat = 2
    /// Moves with every layout change and start, so the next frame is drawn whatever the beat.
    private var version = 0
    private var displayLink: AppDisplayLinkDriver?

    // Under `renderLock`, on a display link's queue.
    private let renderLock = NSLock()
    private var drawn: (state: BeatClockBeatState, version: Int)?
    private static let framesInFlight = 3
    private let inFlight = DispatchSemaphore(value: BeatClockBeatRenderer.framesInFlight)
    private var buffers: [MTLBuffer?] = Array(repeating: nil, count: BeatClockBeatRenderer.framesInFlight)
    private var bufferIndex = 0

    @MainActor
    init(clock: BeatClock, layer: CAMetalLayer, font: NSFont) {
        self.clock = clock
        self.layer = layer
        self.font = font as CTFont
        let device = MTLCreateSystemDefaultDevice()
        self.device = device
        commandQueue = device?.makeCommandQueue()
        let white = { (alpha: CGFloat) in NSColor.white.withAlphaComponent(alpha).cgColor }
        colors = Colors(
            position: white(0.85),
            current: BeatClockLook.cyan.cgColor,
            currentDownbeat: BeatClockLook.paleCyan.cgColor,
            passed: BeatClockLook.cyan.withAlphaComponent(0.22).cgColor,
            coming: white(0.07),
            comingDownbeat: white(0.15),
            pieFill: white(0.07),
            pieEdge: white(0.14),
            wedge: BeatClockLook.cyan.withAlphaComponent(0.9).cgColor)
    }

    func setLayout(_ layout: BeatClockBeatView.Layout) {
        lock.withLock {
            self.layout = layout
            version += 1
        }
    }

    func setScale(_ scale: CGFloat) {
        lock.withLock {
            guard self.scale != scale else { return }
            self.scale = scale
            version += 1
        }
    }

    @MainActor
    func start(view: NSView) {
        let driver = AppDisplayLinkDriver(label: "com.bada.VJDeck.beat-clock-display-link", timedCallback: { [weak self] target, period in
            self?.render(target: target, period: period)
        })
        lock.withLock {
            displayLink = driver
            version += 1
        }
        latency.layerStarted()
        driver.start(for: view)
    }

    func stop() {
        let driver = lock.withLock {
            let driver = displayLink
            displayLink = nil
            return driver
        }
        driver?.stop()
    }

    private func render(target: CFTimeInterval, period: CFTimeInterval) {
        // A driver stopped while its render waits for a drawable (the window covered and shown
        // again) keeps rendering on its own queue after the next one starts: one render at a
        // time owns the render state.
        guard renderLock.try() else { return }
        defer { renderLock.unlock() }
        let (layout, scale, version) = lock.withLock { (self.layout, self.scale, self.version) }
        guard let commandQueue else { return }
        // Shown `lead` after the target: the beat heard then.
        let lead = latency.lead(at: target)
        let state = BeatClockBeatState(beats: clock.reading(at: target, ahead: lead).beats)
        if let drawn, drawn.version == version, state.looksLike(drawn.state) { return }

        guard inFlight.wait(timeout: .now()) == .success else { return }
        var committed = false
        defer { if !committed { inFlight.signal() } }
        autoreleasepool {
            guard let drawable = layer.nextDrawable() else { return }
            let width = drawable.texture.width, height = drawable.texture.height
            guard width > 0, height > 0 else { return }
            // Rows a blit can copy from.
            let bytesPerRow = (width * 4 + 255) / 256 * 256
            guard let buffer = frameBuffer(length: bytesPerRow * height),
                  let context = CGContext(
                      data: buffer.contents(), width: width, height: height, bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow, space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return }
            context.clear(CGRect(x: 0, y: 0, width: width, height: height))
            // The view's flipped points.
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: scale, y: -scale)
            draw(state, layout: layout, in: context)

            guard let commandBuffer = commandQueue.makeCommandBuffer(),
                  let blit = commandBuffer.makeBlitCommandEncoder() else { return }
            blit.copy(from: buffer, sourceOffset: 0, sourceBytesPerRow: bytesPerRow,
                      sourceBytesPerImage: bytesPerRow * height,
                      sourceSize: MTLSize(width: width, height: height, depth: 1),
                      to: drawable.texture, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
            let semaphore = inFlight
            commandBuffer.addCompletedHandler { _ in semaphore.signal() }
            latency.track(drawable, target: target)
            commandBuffer.present(drawable, at: latency.presentTime(target: target, period: period))
            committed = true
            commandBuffer.commit()
            bufferIndex = (bufferIndex + 1) % Self.framesInFlight
            drawn = (state, version)
        }
    }

    /// The buffer for this frame, at least `length` bytes: one per frame in flight, so the GPU
    /// copies from one while the next is drawn.
    private func frameBuffer(length: Int) -> MTLBuffer? {
        if let buffer = buffers[bufferIndex], buffer.length >= length { return buffer }
        let buffer = device?.makeBuffer(length: length, options: .storageModeShared)
        buffers[bufferIndex] = buffer
        return buffer
    }

    private func draw(_ state: BeatClockBeatState, layout: BeatClockBeatView.Layout, in context: CGContext) {
        // The position, right-aligned on its baseline.
        let text = NSAttributedString(string: state.position, attributes: [
            kCTFontAttributeName as NSAttributedString.Key: font,
            kCTForegroundColorAttributeName as NSAttributedString.Key: colors.position,
        ])
        let line = CTLineCreateWithAttributedString(text)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        context.saveGState()
        context.setAllowsFontSmoothing(false)
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: layout.position.maxX - width, y: layout.positionBaseline)
        CTLineDraw(line, context)
        context.restoreGState()

        // Four bars of four beats: the current one lit, the ones before it in its four bars dimmer.
        let cells = layout.cells
        let barGap: CGFloat = 4, cellGap: CGFloat = 1.5
        let barWidth = (cells.width - barGap * 3) / 4
        let cellWidth = (barWidth - cellGap * 3) / 4
        if cellWidth > 0, cells.height > 0 {
            let radius = min(1.5, cellWidth / 2, cells.height / 2)
            for index in 0..<16 {
                let bar = CGFloat(index / 4), cell = CGFloat(index % 4)
                let rect = CGRect(x: cells.minX + bar * (barWidth + barGap) + cell * (cellWidth + cellGap),
                                  y: cells.minY, width: cellWidth, height: cells.height)
                let isDownbeat = index % 4 == 0
                let color: CGColor
                if index == state.cell {
                    color = isDownbeat ? colors.currentDownbeat : colors.current
                } else if index < state.cell {
                    color = colors.passed
                } else {
                    color = isDownbeat ? colors.comingDownbeat : colors.coming
                }
                context.setFillColor(color)
                context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                context.fillPath()
            }
        }

        // The beat's phase as a filling circle, from the top, clockwise.
        let pie = layout.pie
        let radius = min(pie.width, pie.height) / 2 - 1
        guard radius > 0 else { return }
        let center = CGPoint(x: pie.midX, y: pie.midY)
        let circle = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        context.setFillColor(colors.pieFill)
        context.fillEllipse(in: circle)
        context.setStrokeColor(colors.pieEdge)
        context.setLineWidth(0.9)
        context.strokeEllipse(in: circle)
        let fraction = min(max(state.fraction, 0), 1)
        guard fraction > 0.001 else { return }
        // Flipped: -90° is the top, and angles grow clockwise.
        context.move(to: center)
        context.addArc(center: center, radius: radius, startAngle: -.pi / 2,
                       endAngle: -.pi / 2 + 2 * .pi * CGFloat(fraction), clockwise: false)
        context.closePath()
        context.setFillColor(colors.wedge)
        context.fillPath()
    }
}
