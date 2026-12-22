import Foundation
import Metal
import QuartzCore

/// Gets one layer's drawables for a renderer whose frames may also go out over Syphon.
///
/// When a window gets covered, the system can hold on to all of its layer's drawables, and
/// `nextDrawable` then blocks for a second. Nobody sees the window meanwhile, but the Syphon
/// output would freeze with it. So a renderer that publishes waits `patience` at most and then
/// draws its frame for Syphon alone. The request goes on, and the drawable it brings serves the
/// next frame.
///
/// Used from the layer's render thread.
final class DrawableSource: @unchecked Sendable {
    /// A frame at 60 fps: longer than a window on screen takes, unless the GPU is behind.
    static let patience: TimeInterval = 1.0 / 60.0
    /// Frames without a window that the GPU may have waiting. Drawables hold a renderer back when
    /// the GPU is behind; these frames have none.
    static let maxWindowlessFrames = 2

    private let queue = DispatchQueue(label: "com.bada.VJDeck.drawable-source", qos: .userInteractive,
                                      autoreleaseFrequency: .workItem)
    private let request: (CAMetalLayer) -> CAMetalDrawable?
    private let condition = NSCondition()
    // Under `condition`.
    private var requested = false
    private var arrived: CAMetalDrawable?
    private var windowlessFrames = 0

    /// `request` stands in for the layer in tests.
    init(request: @escaping (CAMetalLayer) -> CAMetalDrawable? = { $0.nextDrawable() }) {
        self.request = request
    }

    /// The next drawable. While `publishing`, nil when it takes too long, or at once while an
    /// earlier request still waits. Otherwise it takes as long as the system does.
    func next(from layer: CAMetalLayer, publishing: Bool) -> CAMetalDrawable? {
        condition.lock()
        // Came after its frame gave up: the layer may have been resized since.
        if let drawable = arrived, !Self.fits(drawable, layer) { arrived = nil }
        if !requested && arrived == nil {
            guard publishing else {
                condition.unlock()
                return request(layer)
            }
            requested = true
            queue.async { [self] in
                let drawable = request(layer)
                condition.lock()
                arrived = drawable
                requested = false
                condition.signal()
                condition.unlock()
            }
            let deadline = Date(timeIntervalSinceNow: Self.patience)
            while requested, condition.wait(until: deadline) {}
        } else if !publishing {
            while requested { condition.wait() }
        }
        let drawable = arrived
        arrived = nil
        condition.unlock()
        return drawable
    }

    /// Whether to draw a frame without a window now, or leave it out because the GPU is behind.
    var takesWindowlessFrame: Bool {
        condition.lock()
        defer { condition.unlock() }
        return windowlessFrames < Self.maxWindowlessFrames
    }

    /// Call before committing the buffer of a frame drawn without a window.
    func trackWindowlessFrame(_ commandBuffer: MTLCommandBuffer) {
        condition.lock()
        windowlessFrames += 1
        condition.unlock()
        commandBuffer.addCompletedHandler { [self] _ in
            condition.lock()
            windowlessFrames -= 1
            condition.unlock()
        }
    }

    private static func fits(_ drawable: CAMetalDrawable, _ layer: CAMetalLayer) -> Bool {
        abs(CGFloat(drawable.texture.width) - layer.drawableSize.width) <= 1
            && abs(CGFloat(drawable.texture.height) - layer.drawableSize.height) <= 1
    }
}
