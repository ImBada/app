import CoreText
import Foundation
import Metal

extension FXDefinition {
    /// Draws each cell as the character whose ink matches the cell's mean
    /// brightness, from a glyph atlas made with the pipelines.
    static let asciiArt = FXDefinition(
        id: "ascii-art", displayName: "ASCII Art", category: .stylize, parameters: [
            FXParameter(id: "size", kind: .slider(range: 0.005...0.1, default: 0.025), label: "Cell size",
                        format: .finePercent),
            FXParameter(id: "characters", kind: .dropdown(options: FXASCIIAtlas.sets.map { $0.name }, default: "Standard"),
                        label: "Characters"),
            FXParameter(id: "color", kind: .dropdown(options: ["Original", "White", "Green"], default: "Original"),
                        label: "Color"),
            FXParameter(id: "background", kind: .slider(range: 0...1, default: 0), label: "Background", format: .percent),
            FXParameter(id: "invert", kind: .toggle(default: false), label: "Invert")
        ], fragment: "fxASCIIArt",
        // Each cell reads its mean from the mip level its size spans.
        mipmappedInputWhen: { _ in true },
        lookup: FXLookup { try FXASCIIAtlas.make(device: $0) }
    )
}

/// ASCII Art's glyphs: a 2D array texture of white-on-black coverage, one
/// slice per tone, `FX_ASCII_TONES` slices per character set, from the least
/// ink to the most. Each slice is one character cell of Menlo, as tall as its
/// full block, so the densest block fills its cell. Mip levels keep small
/// cells smooth.
enum FXASCIIAtlas {
    /// The order the characters are listed in does not matter: the atlas
    /// sorts them by the ink they put down.
    static let sets: [(name: String, characters: String)] = [
        ("Standard", " .:-=+*#%@"),
        ("Blocks", " ░▒▓█"),
        ("Binary", " 01")
    ]
    static let height = 192
    private static let fontName = "Menlo-Regular" as CFString

    struct Glyph {
        let character: Character
        /// Coverage, one byte per pixel, top row first.
        let pixels: [UInt8]
        var ink: Int { pixels.reduce(0) { $0 + Int($1) } }
    }

    enum AtlasError: Error {
        case noTexture
    }

    /// The width of a cell at `height`: the full block's.
    static var width: Int { layout.width }

    /// The cell is the full block's shape at `height`. The font size, placement
    /// and horizontal stretch draw the block a pixel past the cell on every
    /// side: its outline sits a little inside its bounding box, and would
    /// otherwise leave the edge pixels partly covered.
    private static let layout: (width: Int, size: CGFloat, origin: CGPoint, stretch: CGFloat) = {
        let unit = CTFontCreateWithName(fontName, 1, nil)
        var block = Array("█".utf16)
        var glyph = CGGlyph()
        _ = CTFontGetGlyphsForCharacters(unit, &block, &glyph, 1)
        let bounds = CTFontGetBoundingRectsForGlyphs(unit, .horizontal, &glyph, nil, 1)
        let width = max(1, Int((bounds.width / bounds.height * CGFloat(height)).rounded()))
        let size = CGFloat(height + 2) / bounds.height
        let stretch = CGFloat(width + 2) / (bounds.width * size)
        return (width, size, CGPoint(x: -1 / stretch - bounds.minX * size, y: -1 - bounds.minY * size), stretch)
    }()

    /// Each set's characters drawn and sorted by ink, least first.
    static func glyphs() -> [[Glyph]] {
        let font = CTFontCreateWithName(fontName, layout.size, nil)
        let space = CGColorSpaceCreateDeviceGray()
        return sets.map { set in
            set.characters.map { character in
                var pixels = [UInt8](repeating: 0, count: width * height)
                pixels.withUnsafeMutableBytes { buffer in
                    guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                                  bitsPerComponent: 8, bytesPerRow: width, space: space,
                                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
                    context.setShouldSmoothFonts(false)
                    context.scaleBy(x: layout.stretch, y: 1)
                    let text = NSAttributedString(string: String(character), attributes: [
                        NSAttributedString.Key(kCTFontAttributeName as String): font,
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
                    ])
                    context.textPosition = layout.origin
                    CTLineDraw(CTLineCreateWithAttributedString(text), context)
                }
                return Glyph(character: character, pixels: pixels)
            }.sorted { $0.ink < $1.ink }
        }
    }

    /// Spreads a set over the tones: tone t shows the character whose share
    /// of the set holds the middle of t's share of the brightness range.
    static func character(forTone tone: Int, count: Int) -> Int {
        min(count - 1, Int((Double(tone) + 0.5) / Double(FX_ASCII_TONES) * Double(count)))
    }

    static func make(device: MTLDevice) throws -> MTLTexture {
        let tones = Int(FX_ASCII_TONES)
        let sets = glyphs()
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type2DArray
        descriptor.pixelFormat = .r8Unorm
        descriptor.width = width
        descriptor.height = height
        descriptor.arrayLength = sets.count * tones
        descriptor.mipmapLevelCount = Int(log2(Double(max(width, height)))) + 1
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw AtlasError.noTexture }
        for (setIndex, set) in sets.enumerated() {
            for tone in 0..<tones {
                var pixels = set[character(forTone: tone, count: set.count)].pixels
                var size = (width: width, height: height)
                for level in 0..<descriptor.mipmapLevelCount {
                    if level > 0 { (pixels, size) = halve(pixels, size) }
                    texture.replace(region: MTLRegionMake2D(0, 0, size.width, size.height), mipmapLevel: level,
                                    slice: setIndex * tones + tone, withBytes: pixels,
                                    bytesPerRow: size.width, bytesPerImage: pixels.count)
                }
            }
        }
        return texture
    }

    /// The next mip level: each pixel the mean of up to 2 × 2 above it. On an
    /// odd side the last pixel also takes the leftover row or column, so
    /// every pixel of the glyph reaches the smallest levels.
    static func halve(_ pixels: [UInt8], _ size: (width: Int, height: Int))
        -> ([UInt8], (width: Int, height: Int)) {
        let next = (width: max(1, size.width / 2), height: max(1, size.height / 2))
        var out = [UInt8](repeating: 0, count: next.width * next.height)
        for y in 0..<next.height {
            for x in 0..<next.width {
                var sum = 0
                var count = 0
                for sy in (2 * y)..<(y == next.height - 1 ? size.height : 2 * y + 2) {
                    for sx in (2 * x)..<(x == next.width - 1 ? size.width : 2 * x + 2) {
                        sum += Int(pixels[sy * size.width + sx])
                        count += 1
                    }
                }
                out[y * next.width + x] = UInt8((sum + count / 2) / count)
            }
        }
        return (out, next)
    }
}
