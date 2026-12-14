import AppKit
import CoreImage
import ImageIO
import Metal
import UniformTypeIdentifiers
import XCTest

/// The effect picker shows each effect on the same sample image, from PNGs in
/// the asset catalog that these tests draw with the effects themselves. After
/// an effect changes how it looks, or one is added or removed, redraw them:
///
///     TEST_RUNNER_VJDECK_WRITE_FX_PREVIEWS=1 xcodebuild test -project VJDeck.xcodeproj -scheme VJDeck \
///         -destination 'platform=macOS' -only-testing:VJDeckTests/FXPreviewsTests
final class FXPreviewsTests: XCTestCase {
    private static let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/Assets.xcassets/FXPreviews")
    private static var redrawing: Bool { ProcessInfo.processInfo.environment["VJDECK_WRITE_FX_PREVIEWS"] == "1" }
    private static let redraw = "redraw the previews as FXPreviewsTests' comment says"

    /// Every effect has one preview, and no removed effect keeps one.
    func testEveryEffectHasAPreview() throws {
        if Self.redrawing { throw XCTSkip("redrawing") }
        let sets = try FileManager.default.contentsOfDirectory(atPath: Self.folder.path).filter { $0.hasSuffix(".imageset") }
        XCTAssertEqual(Set(sets), Set(FXDefinition.all.map { FXPicker.previewName(of: $0) + ".imageset" }), Self.redraw)
        for definition in FXDefinition.all {
            let image = try XCTUnwrap(Self.stored(definition), "\(definition.id): \(Self.redraw)")
            XCTAssertEqual(image.width, FXPreviewRenderer.width, definition.id)
            XCTAssertEqual(image.height, FXPreviewRenderer.height, definition.id)
        }
    }

    /// The previews show what the effects draw now.
    func testPreviewsMatchWhatTheEffectsDraw() throws {
        guard let queue = MetalRenderer.deckCommandQueue else { throw XCTSkip("Metal unavailable") }
        let drawn = try FXPreviewRenderer(device: queue.device).render(FXDefinition.all)
        XCTAssertEqual(Set(drawn.keys), Set(FXDefinition.all.map(\.id)))
        try assertUpright(try XCTUnwrap(drawn["invert"]))
        if Self.redrawing { return try write(drawn) }
        for definition in FXDefinition.all {
            guard let image = drawn[definition.id], let stored = Self.stored(definition) else { continue }
            // Allows for rounding on another GPU. A changed effect moves more
            // values, even one that only moves edges, like a wider Blur.
            XCTAssertLessThan(try Self.changedShare(image, stored), 0.002, "\(definition.id): \(Self.redraw)")
        }
    }

    /// The sample's white band leans right toward the top, so inverted it is
    /// dark at the top right and the bottom middle.
    private func assertUpright(_ inverted: CGImage) throws {
        let pixels = try Self.pixels(inverted)
        func brightness(x: Double, y: Int) -> Int {
            let offset = (y * FXPreviewRenderer.width + Int(x * Double(FXPreviewRenderer.width))) * 4
            return Int(pixels[offset]) + Int(pixels[offset + 1]) + Int(pixels[offset + 2])
        }
        XCTAssertLessThan(brightness(x: 0.62, y: 2), 3 * 60, "band at the top right")
        XCTAssertLessThan(brightness(x: 0.50, y: FXPreviewRenderer.height - 3), 3 * 60, "band at the bottom middle")
        XCTAssertGreaterThan(brightness(x: 0.50, y: 2), 3 * 100, "no band at the top middle")
    }

    private static func imageURL(_ definition: FXDefinition) -> URL {
        folder.appendingPathComponent(FXPicker.previewName(of: definition) + ".imageset")
            .appendingPathComponent(definition.id + ".png")
    }

    private static func stored(_ definition: FXDefinition) -> CGImage? {
        CGImageSourceCreateWithURL(imageURL(definition) as CFURL, nil)
            .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    }

    /// RGBA rows from the top, premultiplied, in sRGB.
    private static func pixels(_ image: CGImage) throws -> [UInt8] {
        let width = FXPreviewRenderer.width
        let height = FXPreviewRenderer.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return bytes
    }

    /// The share of color values more than a few steps apart.
    private static func changedShare(_ a: CGImage, _ b: CGImage) throws -> Double {
        let changed = zip(try pixels(a), try pixels(b)).count { abs(Int($0) - Int($1)) > 8 }
        return Double(changed) / Double(FXPreviewRenderer.width * FXPreviewRenderer.height * 4)
    }

    private static let catalogInfo = """
          "info" : {
            "author" : "xcode",
            "version" : 1
          }
        """

    /// Replaces the folder, so a removed effect's preview goes too.
    private func write(_ drawn: [String: CGImage]) throws {
        let files = FileManager.default
        if files.fileExists(atPath: Self.folder.path) { try files.removeItem(at: Self.folder) }
        try files.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        try Data("{\n\(Self.catalogInfo)\n}\n".utf8).write(to: Self.folder.appendingPathComponent("Contents.json"))
        for definition in FXDefinition.all {
            let url = Self.imageURL(definition)
            let set = url.deletingLastPathComponent()
            try files.createDirectory(at: set, withIntermediateDirectories: true)
            let contents = """
                {
                  "images" : [
                    {
                      "filename" : "\(url.lastPathComponent)",
                      "idiom" : "universal",
                      "scale" : "2x"
                    }
                  ],
                \(Self.catalogInfo)
                }

                """
            try Data(contents.utf8).write(to: set.appendingPathComponent("Contents.json"))
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString,
                                                                            1, nil))
            CGImageDestinationAddImage(destination, try XCTUnwrap(drawn[definition.id]), nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination), definition.id)
        }
    }
}

/// Draws each effect alone on `sample`, as `showcase` sets it up.
private final class FXPreviewRenderer {
    static let width = 192
    static let height = 108
    /// Effects that move with time draw this moment of the shader clock, and
    /// ones that count from their appearance draw their first frame.
    private static let time: CFTimeInterval = 1

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let context: CIContext

    init(device: MTLDevice) throws {
        self.device = device
        queue = try XCTUnwrap(device.makeCommandQueue())
        context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
    }

    func render(_ definitions: [FXDefinition]) throws -> [String: CGImage] {
        let loader = FXPipelines.loader(device: device)
        _ = try loader.wait()
        let processor = FXProcessor(loader: loader)
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        let source = try XCTUnwrap(makeTexture(storage: .private, usage: [.shaderRead, .shaderWrite, .renderTarget]))
        context.render(Self.fitted(Self.sample), to: source, commandBuffer: buffer,
                       bounds: CGRect(x: 0, y: 0, width: Self.width, height: Self.height),
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        var outputs: [(String, MTLTexture)] = []
        for definition in definitions {
            let (instance, frames) = Self.showcase(definition)
            let chain = FXChain([instance])
            var result = source
            for frame in 0..<frames {
                result = processor.process(input: source, chain: chain,
                                           targetTimestamp: FXProcessor.timeEpoch + Self.time + Double(frame) / 60,
                                           commandBuffer: buffer)
            }
            // The next effect reuses the processor's textures, so copy each result out.
            let copy = try XCTUnwrap(makeTexture(storage: .shared, usage: [.shaderRead]))
            let blit = try XCTUnwrap(buffer.makeBlitCommandEncoder())
            blit.copy(from: result, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                      sourceSize: MTLSize(width: Self.width, height: Self.height, depth: 1),
                      to: copy, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
            blit.endEncoding()
            outputs.append((definition.id, copy))
        }
        buffer.commit()
        buffer.waitUntilCompleted()
        XCTAssertEqual(buffer.status, .completed)
        var images: [String: CGImage] = [:]
        for (id, texture) in outputs { images[id] = try Self.image(of: texture) }
        return images
    }

    /// The effect at its defaults, except where those change little or nothing
    /// on a still frame. Those get values that show what they do, and Feedback
    /// runs for several frames to build its trails.
    private static func showcase(_ definition: FXDefinition) -> (instance: FXInstance, frames: Int) {
        switch definition.id {
        case FXDefinition.colorAdjust.id:
            return (FXInstance(definition, parameters: ["hue": .slider(120), "saturation": .slider(1.3)]), 1)
        case FXDefinition.transform.id:
            return (FXInstance(definition, parameters: ["scale": .slider(0.75), "rotation": .slider(12)]), 1)
        case FXDefinition.feedback.id:
            return (FXInstance(definition, parameters: ["amount": .slider(0.93), "zoom": .slider(0.06),
                                                        "rotation": .slider(2.5)]), 30)
        case FXDefinition.strobe.id:
            // Its first frame is the flash, full white at the defaults. Under
            // a lower mix, the frame shows through it.
            return (FXInstance(definition, mix: 0.6), 1)
        default:
            return (FXInstance(definition), 1)
        }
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
