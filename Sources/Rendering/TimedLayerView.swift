import AppKit
import CoreText
import Metal
import QuartzCore

/// What a `TimedLayerView` shows and how it draws it. Called on the display link's queue, one
/// frame at a time; `Layout` is what the main thread sets.
protocol TimedLayerDrawing: AnyObject, Sendable {
    associatedtype Layout: Equatable, Sendable
    associatedtype Content

    /// Names the measured delay in the log (`PresentationLatency`).
    var name: String { get }
    var queueLabel: String { get }
    /// What a frame aimed at `target` that reaches the screen `lead` seconds later shows.
    func content(at target: CFTimeInterval, lead: Double) -> Content
    /// Whether a frame showing `drawn` already shows `content`, so it needs no new one.
    func content(_ content: Content, looksLike drawn: Content) -> Bool
    /// Draws in the view's flipped points.
    func draw(_ content: Content, layout: Layout, in context: CGContext)
}

/// A small view whose content moves with time: the BPM Clock's beat, the timecode. It draws on a
/// display-link queue into a Metal layer that measures when its frames reach the screen
/// (`PresentationLatency`), so each shows what is true then. The main thread only places it and
/// starts and stops it.
@MainActor
class TimedLayerView<Drawing: TimedLayerDrawing>: NSView {
    /// Where its parts go, in its own flipped points.
    var parts: Drawing.Layout {
        didSet { if parts != oldValue { renderer.setLayout(parts) } }
    }

    private let metalLayer = CAMetalLayer()
    private let renderer: TimedLayerRenderer<Drawing>
    private var isRunning = false

    init(drawing: Drawing, parts: Drawing.Layout) {
        self.parts = parts
        renderer = TimedLayerRenderer(drawing: drawing, layout: parts, layer: metalLayer)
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

    /// Draws while running: its window runs it while it shows.
    func setRunning(_ running: Bool) {
        guard running != isRunning, !running || window != nil else { return }
        isRunning = running
        if running {
            renderer.start(view: self)
        } else {
            renderer.stop()
        }
    }
}

/// Frames drawn and not yet copied by the GPU, each in its own buffer.
private let timedLayerFramesInFlight = 3

/// Draws a `TimedLayerView` on the display link's queue: the frame is drawn with Core Graphics
/// into a buffer, then copied into the layer's drawable. Only a frame that changes is drawn.
private final class TimedLayerRenderer<Drawing: TimedLayerDrawing>: @unchecked Sendable {
    let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let drawing: Drawing
    private let layer: CAMetalLayer
    private let latency: PresentationLatency
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private let lock = NSLock()
    // Under the lock.
    private var layout: Drawing.Layout
    private var scale: CGFloat = 2
    /// Moves with every layout change and start, so the next frame is drawn whatever it shows.
    private var version = 0
    private var displayLink: AppDisplayLinkDriver?

    // Under `renderLock`, on a display link's queue.
    private let renderLock = NSLock()
    private var drawn: (content: Drawing.Content, version: Int)?
    private let inFlight = DispatchSemaphore(value: timedLayerFramesInFlight)
    private var buffers: [MTLBuffer?] = Array(repeating: nil, count: timedLayerFramesInFlight)
    private var bufferIndex = 0

    init(drawing: Drawing, layout: Drawing.Layout, layer: CAMetalLayer) {
        self.drawing = drawing
        self.layout = layout
        self.layer = layer
        latency = PresentationLatency(name: drawing.name)
        let device = MTLCreateSystemDefaultDevice()
        self.device = device
        commandQueue = device?.makeCommandQueue()
    }

    func setLayout(_ layout: Drawing.Layout) {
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
        let driver = AppDisplayLinkDriver(label: drawing.queueLabel, frameCallback: { [weak self] target in
            self?.render(target: target)
        })
        lock.withLock {
            displayLink = driver
            version += 1
        }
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

    private func render(target: CFTimeInterval) {
        // A driver stopped while its render waits for a drawable (the window covered and shown
        // again) keeps rendering on its own queue after the next one starts: one render at a
        // time owns the render state.
        guard renderLock.try() else { return }
        defer { renderLock.unlock() }
        let (layout, scale, version) = lock.withLock { (self.layout, self.scale, self.version) }
        guard let commandQueue else { return }
        // Shown `lead` after the target: what is true then.
        let content = drawing.content(at: target, lead: latency.lead(at: target))
        if let drawn, drawn.version == version, drawing.content(content, looksLike: drawn.content) { return }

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
            drawing.draw(content, layout: layout, in: context)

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
            commandBuffer.present(drawable)
            committed = true
            commandBuffer.commit()
            bufferIndex = (bufferIndex + 1) % timedLayerFramesInFlight
            drawn = (content, version)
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
}

extension CGContext {
    /// Draws `line` on a baseline that starts at `origin`, in a context flipped to a view's points.
    func drawFlipped(_ line: CTLine, at origin: CGPoint) {
        saveGState()
        setAllowsFontSmoothing(false)
        textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        textPosition = origin
        CTLineDraw(line, self)
        restoreGState()
    }
}
