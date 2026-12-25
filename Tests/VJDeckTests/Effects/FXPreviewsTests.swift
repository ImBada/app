import AppKit
import CoreImage
import ImageIO
import Metal
import UniformTypeIdentifiers
import XCTest

/// The effect picker shows each effect on the same sample image, from PNGs in
/// the asset catalog that these tests draw with the effects themselves: a
/// still, and for an effect that moves, a strip of its loop's frames. After an
/// effect changes how it looks, or one is added or removed, redraw them:
///
///     TEST_RUNNER_VJDECK_WRITE_FX_PREVIEWS=1 xcodebuild test -project VJDeck.xcodeproj -scheme VJDeck \
///         -destination 'platform=macOS' -only-testing:VJDeckTests/FXPreviewsTests
final class FXPreviewsTests: XCTestCase {
    fileprivate static let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/Assets.xcassets/FXPreviews")
    private static var redrawing: Bool { ProcessInfo.processInfo.environment["VJDECK_WRITE_FX_PREVIEWS"] == "1" }
    private static let redraw = "redraw the previews as FXPreviewsTests' comment says"

    /// One image the picker reads: an effect's still, or the strip of its loop.
    private struct Asset {
        let definition: FXDefinition
        let motion: FXPreviewLoop?
        var name: String { motion == nil ? FXPicker.previewName(of: definition) : FXPicker.motionName(of: definition) }
        var url: URL {
            FXPreviewsTests.folder.appendingPathComponent(name + ".imageset")
                .appendingPathComponent(definition.id + (motion == nil ? "" : "-motion") + ".png")
        }
        var width: Int { FXPreviewRenderer.width * (motion?.frames ?? 1) }
        var stored: CGImage? {
            CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        }

        /// The still is a loop's first frame.
        func image(_ drawn: [String: [CGImage]]) throws -> CGImage {
            let frames = try XCTUnwrap(drawn[definition.id], definition.id)
            return motion == nil ? try XCTUnwrap(frames.first) : try FXPreviewsTests.strip(frames)
        }
    }

    private static let assets: [Asset] = FXDefinition.all.flatMap { definition in
        [Asset(definition: definition, motion: nil)]
            + (definition.previewLoop.map { [Asset(definition: definition, motion: $0)] } ?? [])
    }

    /// Every effect has its images, and no removed effect keeps any.
    func testEveryEffectHasAPreview() throws {
        if Self.redrawing { throw XCTSkip("redrawing") }
        let sets = try FileManager.default.contentsOfDirectory(atPath: Self.folder.path).filter { $0.hasSuffix(".imageset") }
        XCTAssertEqual(Set(sets), Set(Self.assets.map { $0.name + ".imageset" }), Self.redraw)
        for asset in Self.assets {
            let image = try XCTUnwrap(asset.stored, "\(asset.name): \(Self.redraw)")
            XCTAssertEqual(image.width, asset.width, asset.name)
            XCTAssertEqual(image.height, FXPreviewRenderer.height, asset.name)
        }
    }

    /// The previews show what the effects draw now.
    func testPreviewsMatchWhatTheEffectsDraw() throws {
        guard let queue = MetalRenderer.deckCommandQueue else { throw XCTSkip("Metal unavailable") }
        let drawn = try FXPreviewRenderer(device: queue.device).render(FXDefinition.all)
        XCTAssertEqual(Set(drawn.keys), Set(FXDefinition.all.map(\.id)))
        try assertUpright(try XCTUnwrap(drawn["invert"]?.first))
        for definition in FXDefinition.all {
            guard let loop = definition.previewLoop else { continue }
            let id = definition.id
            let frames = try XCTUnwrap(drawn[id], id)
            XCTAssertEqual(frames.count, loop.frames, id)
            XCTAssertGreaterThan(try Self.changedShare(frames[0], frames[frames.count / 2]), 0.01, "\(id) moves")
        }
        if Self.redrawing { return try write(drawn) }
        // The paravirtual GPU of CI runners differs by up to about 1 % (Chroma
        // Key), past what a changed effect moves. The previews are drawn on
        // real GPUs, so only those compare.
        if queue.device.name.contains("Paravirtual") { return }
        for asset in Self.assets {
            guard let stored = asset.stored else { continue }
            // Allows for rounding on another GPU. A changed effect moves more
            // values, even one that only moves edges, like a wider Blur.
            XCTAssertLessThan(try Self.changedShare(try asset.image(drawn), stored), 0.002,
                              "\(asset.name): \(Self.redraw)")
        }
    }

    /// The sample's white band leans right toward the top, so inverted it is
    /// dark at the top right and the bottom middle.
    private func assertUpright(_ inverted: CGImage) throws {
        let pixels = try Self.pixels(inverted)
        func brightness(x: Double, y: Int) -> Int {
            let offset = (y * inverted.width + Int(x * Double(inverted.width))) * 4
            return Int(pixels[offset]) + Int(pixels[offset + 1]) + Int(pixels[offset + 2])
        }
        XCTAssertLessThan(brightness(x: 0.62, y: 2), 3 * 60, "band at the top right")
        XCTAssertLessThan(brightness(x: 0.50, y: inverted.height - 3), 3 * 60, "band at the bottom middle")
        XCTAssertGreaterThan(brightness(x: 0.50, y: 2), 3 * 100, "no band at the top middle")
    }

    /// The frames side by side, left to right.
    fileprivate static func strip(_ frames: [CGImage]) throws -> CGImage {
        let width = FXPreviewRenderer.width
        let height = FXPreviewRenderer.height
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width * frames.count, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info
        ))
        for (index, frame) in frames.enumerated() {
            context.draw(frame, in: CGRect(x: index * width, y: 0, width: width, height: height))
        }
        return try XCTUnwrap(context.makeImage())
    }

    /// RGBA rows from the top, premultiplied, in sRGB.
    private static func pixels(_ image: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }

    /// The share of color values more than a few steps apart.
    private static func changedShare(_ a: CGImage, _ b: CGImage) throws -> Double {
        guard a.width == b.width, a.height == b.height else { return 1 }
        let changed = zip(try pixels(a), try pixels(b)).count { abs(Int($0) - Int($1)) > 8 }
        return Double(changed) / Double(a.width * a.height * 4)
    }

    private static let catalogInfo = """
          "info" : {
            "author" : "xcode",
            "version" : 1
          }
        """

    /// Replaces the folder, so a removed effect's images go too.
    private func write(_ drawn: [String: [CGImage]]) throws {
        let files = FileManager.default
        if files.fileExists(atPath: Self.folder.path) { try files.removeItem(at: Self.folder) }
        try files.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        try Data("{\n\(Self.catalogInfo)\n}\n".utf8).write(to: Self.folder.appendingPathComponent("Contents.json"))
        for asset in Self.assets {
            let set = asset.url.deletingLastPathComponent()
            try files.createDirectory(at: set, withIntermediateDirectories: true)
            let contents = """
                {
                  "images" : [
                    {
                      "filename" : "\(asset.url.lastPathComponent)",
                      "idiom" : "universal",
                      "scale" : "2x"
                    }
                  ],
                \(Self.catalogInfo)
                }

                """
            try Data(contents.utf8).write(to: set.appendingPathComponent("Contents.json"))
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(asset.url as CFURL,
                                                                            UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try asset.image(drawn), nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination), asset.name)
        }
    }
}

/// Draws each effect alone on `sample`, as `showcase` sets it up.
private final class FXPreviewRenderer {
    static let width = 192
    static let height = 108
    /// Effects that move with time draw this moment of the shader clock, and
    /// ones that count from their appearance draw their first frame, or the
    /// one `lead` after it.
    private static let time: CFTimeInterval = 1
    /// The deck the sample plays on. Displace reading it bends the sample by itself.
    private static let deck = 2

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let context: CIContext

    init(device: MTLDevice) throws {
        self.device = device
        queue = try XCTUnwrap(device.makeCommandQueue())
        context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
    }

    /// Each effect's frames: its still, or its loop, which starts with the still.
    func render(_ definitions: [FXDefinition]) throws -> [String: [CGImage]] {
        let loader = FXPipelines.loader(device: device)
        _ = try loader.wait()
        let processor = FXProcessor(loader: loader)
        // Clock and Time Left start at 10:09:58, a quarter into the second so that rounding never shows another.
        processor.timeOfDay = { [start = FXProcessor.timeEpoch + Self.time] in 36_598.25 + $0 - start }
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        let source = try XCTUnwrap(makeTexture(storage: .private, usage: [.shaderRead, .shaderWrite, .renderTarget]))
        context.render(Self.fitted(Self.sample), to: source, commandBuffer: buffer,
                       bounds: CGRect(x: 0, y: 0, width: Self.width, height: Self.height),
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        var outputs: [(String, [MTLTexture])] = []
        for definition in definitions {
            let kept = try frames(of: definition, processor: processor, source: source, buffer: buffer)
            outputs.append((definition.id, kept))
        }
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(buffer.status, .completed)
        var images: [String: [CGImage]] = [:]
        for (id, textures) in outputs { images[id] = try textures.map(Self.image(of:)) }
        return images
    }

    /// One effect's frames, copied out of the processor. Kept out of `render`
    /// and written with plain loops: Swift 6.1 (Xcode 16.3, CI) crashed
    /// type-checking the inline version.
    private func frames(of definition: FXDefinition, processor: FXProcessor, source: MTLTexture,
                        buffer: MTLCommandBuffer) throws -> [MTLTexture] {
        let showcase = Self.showcase(definition)
        let chain = FXChain([showcase.instance])
        // A loop keeps each of its frames, from the still on. Otherwise
        // only the last frame is kept, after any that build up Feedback.
        let loop = definition.previewLoop
        var shown: [TimeInterval] = []
        if let loop {
            for frame in 0..<loop.frames { shown.append(Double(frame) * loop.duration / Double(loop.frames)) }
        } else {
            for frame in 0..<showcase.frames { shown.append(Double(frame) / 60) }
        }
        // Effects that show earlier frames need a moving picture, and
        // half a second of it before the first frame shown.
        let moving = definition.frames != nil
        var offsets: [TimeInterval] = []
        if moving {
            for frame in -30..<0 { offsets.append(Double(frame) / 60) }
        }
        let lead = Self.lead(definition)
        if lead > 0 { offsets.append(-lead) }
        offsets.append(contentsOf: shown)
        var pages: [UUID: FXPagePicture] = [:]
        if definition.webPage != nil {
            pages[showcase.instance.id] = FXPagePicture(texture: try Self.page(device: device), revision: 1)
        }
        var kept: [MTLTexture] = []
        for index in offsets.indices {
            let offset = offsets[index]
            var input = source
            if moving { input = try movingSource(at: offset, buffer: buffer) }
            // An effect that reads a deck reads the sample's own deck.
            let result = processor.process(input: input, chain: chain,
                                           targetTimestamp: FXProcessor.timeEpoch + Self.time + offset,
                                           commandBuffer: buffer, ownDeck: Self.deck, pages: pages)
            // The first frame only starts allocating the stored frames.
            if index == 0 && moving { processor.waitForFrameRings() }
            let isLast = index == offsets.count - 1
            guard (loop != nil && offset >= 0) || isLast else { continue }
            // The next frame reuses the processor's textures, so copy each result out.
            kept.append(try copyOut(result, buffer: buffer))
        }
        return kept
    }

    private func copyOut(_ texture: MTLTexture, buffer: MTLCommandBuffer) throws -> MTLTexture {
        let copy = try XCTUnwrap(makeTexture(storage: .shared, usage: [.shaderRead]))
        let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: Self.width, height: Self.height, depth: 1),
                  to: copy, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
        blit.endEncoding()
        return copy
    }

    /// The effect at its defaults, except where those change little or nothing
    /// on a still frame. Those get values that show what they do, and Feedback
    /// runs for several frames to build its trails.
    private static func showcase(_ definition: FXDefinition) -> (instance: FXInstance, frames: Int) {
        switch definition.id {
        case FXDefinition.colorAdjust.id:
            return (FXInstance(definition, parameters: ["hue": .slider(120), "saturation": .slider(1.3)]), 1)
        case FXDefinition.chromaKey.id:
            // The sample has no green screen, so the key takes out its
            // background gradient, whose middle is this color, and leaves the
            // shapes. The gradient's dark violet corner is too far off and stays.
            return (FXInstance(definition, parameters: ["keyColor": .color(SIMD4(0.315, 0.325, 0.6, 1))]), 1)
        case FXDefinition.asciiArt.id, FXDefinition.halftone.id:
            // The default cells are 2–3 pixels at this size, too small to read.
            return (FXInstance(definition, parameters: ["size": .slider(0.08)]), 1)
        case FXDefinition.transform.id:
            return (FXInstance(definition, parameters: ["scale": .slider(0.75), "rotation": .slider(12)]), 1)
        case FXDefinition.crop.id:
            return (FXInstance(definition, parameters: ["left": .slider(0.2), "right": .slider(0.2),
                                                        "top": .slider(0.15), "bottom": .slider(0.15)]), 1)
        case FXDefinition.displace.id:
            // Bent by its own shapes, at the sample's own deck.
            return (FXInstance(definition, parameters: ["source": .dropdown("Deck \(deck)"), "amount": .slider(0.12),
                                                        "angle": .slider(45)]), 1)
        case FXDefinition.echo.id:
            // A second of the moving sample (`movingSource`) builds the echoes.
            return (FXInstance(definition, parameters: ["mode": .dropdown("Lighten"), "decay": .slider(0.2)]), 60)
        case FXDefinition.feedback.id:
            return (FXInstance(definition, parameters: ["amount": .slider(0.93), "zoom": .slider(0.06),
                                                        "rotation": .slider(2.5)]), 30)
        case FXDefinition.strobe.id:
            // Its first frame is the flash, full white at the defaults. Under
            // a lower mix, the frame shows through it. Its loop flashes at
            // 2 Hz, within the three flashes a second that photosensitivity
            // guidelines allow, so its previewLoop holds a flash and a gap.
            return (FXInstance(definition, mix: 0.6, parameters: ["speed": .slider(2)]), 1)
        case FXDefinition.countdown.id:
            // Its last three numbers, then the text.
            return (FXInstance(definition, parameters: ["length": .slider(3)]), 1)
        case FXDefinition.timeLeft.id:
            // An hour and a second left at 10:09:58, so most digits change.
            return (FXInstance(definition, parameters: ["until": .text("11:09:59"), "minus": .toggle(true)]), 1)
        case "browser-source":
            // `page` over the sample, as large as leaves some of that around it.
            return (FXInstance(definition, parameters: ["page": .text("file:///page.html"), "size": .slider(0.74)]), 1)
        default:
            return (FXInstance(definition), 1)
        }
    }

    /// How long an effect that counts from its appearance has run at its
    /// first frame shown. Countdown's first number is still arriving when it
    /// appears.
    private static func lead(_ definition: FXDefinition) -> TimeInterval {
        definition.id == FXDefinition.countdown.id ? 0.5 : 0
    }

    /// The sample circling the frame once a second, a sixteenth of its width
    /// from the center, so loops of a second have no seam.
    private func movingSource(at offset: TimeInterval, buffer: MTLCommandBuffer) throws -> MTLTexture {
        let texture = try XCTUnwrap(makeTexture(storage: .private, usage: [.shaderRead, .shaderWrite, .renderTarget]))
        let angle = 2 * Double.pi * offset
        let radius = Double(Self.width) / 16
        let frame = CGRect(x: 0, y: 0, width: Self.width, height: Self.height)
        let image = Self.fitted(Self.sample).clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: radius * cos(angle), y: radius * sin(angle)))
            .cropped(to: frame)
        context.render(image, to: texture, commandBuffer: buffer, bounds: frame,
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        return texture
    }

    /// What Browser Source shows: a browser window with a page of a heading, a picture and some lines,
    /// clear around its corners.
    private static func page(device: MTLDevice) throws -> MTLTexture {
        let width = 1280, height = 720
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info))
        func fill(_ rect: CGRect, radius: CGFloat = 0, _ color: NSColor) {
            context.setFillColor(color.cgColor)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.fillPath()
        }
        func gray(_ white: CGFloat) -> NSColor { NSColor(srgbRed: white, green: white, blue: white, alpha: 1) }
        // From the bottom up, as Core Graphics counts.
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.addPath(CGPath(roundedRect: bounds, cornerWidth: 56, cornerHeight: 56, transform: nil))
        context.clip()
        fill(bounds, gray(0.98))
        fill(CGRect(x: 0, y: 584, width: 1280, height: 136), gray(0.84))
        for (index, color) in [NSColor(srgbRed: 1, green: 0.37, blue: 0.34, alpha: 1), NSColor(srgbRed: 1, green: 0.74, blue: 0.18, alpha: 1),
                               NSColor(srgbRed: 0.16, green: 0.79, blue: 0.25, alpha: 1)].enumerated() {
            fill(CGRect(x: 52 + index * 76, y: 624, width: 52, height: 52), radius: 26, color)
        }
        fill(CGRect(x: 320, y: 616, width: 900, height: 72), radius: 36, gray(1))
        fill(CGRect(x: 72, y: 440, width: 620, height: 84), radius: 16, gray(0.16))
        for (index, length) in [500, 560, 420, 520].enumerated() {
            fill(CGRect(x: 72, y: 340 - index * 88, width: length, height: 44), radius: 16, gray(0.68))
        }
        fill(CGRect(x: 768, y: 76, width: 440, height: 448), radius: 32, NSColor(srgbRed: 0.04, green: 0.52, blue: 1, alpha: 1))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: try XCTUnwrap(context.data),
                        bytesPerRow: width * 4)
        return texture
    }

    private func makeTexture(storage: MTLStorageMode, usage: MTLTextureUsage) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: Self.width, height: Self.height, mipmapped: false
        )
        descriptor.storageMode = storage
        descriptor.usage = usage
        return device.makeTexture(descriptor: descriptor)
    }

    /// Scaled to fill, centered, over black as a deck's source is, and flipped
    /// so that the texture's first row is the image's top.
    private static func fitted(_ image: CIImage) -> CIImage {
        let extent = image.extent
        let width = CGFloat(Self.width)
        let height = CGFloat(Self.height)
        let scale = max(width / extent.width, height / extent.height)
        let transform = CGAffineTransform(translationX: -extent.midX, y: -extent.midY)
            .concatenating(CGAffineTransform(scaleX: scale, y: -scale))
            .concatenating(CGAffineTransform(translationX: width / 2, y: height / 2))
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        return image.transformed(by: transform)
            .composited(over: CIImage(color: .black).cropped(to: frame))
            .cropped(to: frame)
    }

    /// A shared BGRA texture, premultiplied, as an image.
    private static func image(of texture: MTLTexture) throws -> CGImage {
        let bytesPerRow = texture.width * 4
        var data = Data(count: bytesPerRow * texture.height)
        data.withUnsafeMutableBytes { bytes in
            texture.getBytes(bytes.baseAddress!, bytesPerRow: bytesPerRow,
                             from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        return try XCTUnwrap(CGImage(
            width: texture.width, height: texture.height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: bytesPerRow, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil, shouldInterpolate: true,
            intent: .defaultIntent
        ))
    }

    /// A gradient with shapes and a bright band, so that color, geometry and
    /// edge effects all show.
    private static let sample: CIImage = {
        let width = 384
        let height = 216
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let w = CGFloat(width)
        let h = CGFloat(height)
        let colors = [NSColor(srgbRed: 0.17, green: 0.06, blue: 0.33, alpha: 1).cgColor,
                      NSColor(srgbRed: 0.46, green: 0.59, blue: 0.87, alpha: 1).cgColor] as CFArray
        if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
            context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: h), end: CGPoint(x: w, y: 0), options: [])
        }
        func disc(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ color: NSColor) {
            context.setFillColor(color.cgColor)
            context.fillEllipse(in: CGRect(x: x * w - radius * h, y: (1 - y) * h - radius * h,
                                           width: 2 * radius * h, height: 2 * radius * h))
        }
        disc(0.28, 0.42, 0.24, NSColor(srgbRed: 1, green: 0.30, blue: 0.55, alpha: 1))
        disc(0.72, 0.62, 0.28, NSColor(srgbRed: 0.23, green: 0.82, blue: 1, alpha: 1))
        disc(0.60, 0.20, 0.11, NSColor(srgbRed: 1, green: 0.82, blue: 0.23, alpha: 1))
        context.setFillColor(NSColor(white: 1, alpha: 0.9).cgColor)
        context.beginPath()
        context.move(to: CGPoint(x: 0.46 * w, y: 0))
        context.addLine(to: CGPoint(x: 0.54 * w, y: 0))
        context.addLine(to: CGPoint(x: 0.66 * w, y: h))
        context.addLine(to: CGPoint(x: 0.58 * w, y: h))
        context.closePath()
        context.fillPath()
        return CIImage(cgImage: context.makeImage()!)
    }()
}
