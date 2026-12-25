import AppKit
import CoreText

/// The same slot colors are used by buttons, the overview, and the Metal waveform.
/// Reserve red for the playhead, green for markers, and white for the CUE point.
enum HotCuePalette {
    static let slotCount = 8
    private static let colors: [SIMD3<Float>] = [
        SIMD3(0.76, 0.52, 0.98), // Lilac
        SIMD3(1.00, 0.56, 0.04), // Orange
        SIMD3(1.00, 0.91, 0.20), // Yellow
        SIMD3(1.00, 0.23, 0.66), // Hot pink
        SIMD3(0.10, 0.92, 1.00), // Cyan
        SIMD3(0.24, 0.46, 0.96), // Blue
        SIMD3(0.78, 0.51, 0.29), // Copper
        SIMD3(0.53, 0.59, 0.66)  // Slate
    ]

    static func rgb(for index: Int) -> SIMD3<Float> {
        colors[max(0, min(index, slotCount - 1))]
    }

    static func nsColor(for index: Int) -> NSColor {
        let rgb = rgb(for: index)
        return NSColor(srgbRed: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1)
    }
}

/// The numbered square a hot cue shows on the waveform and the overview bar. Triangles are the
/// CUE point and markers.
enum HotCueBadge {
    static let digitColor = NSColor(srgbRed: 0.04, green: 0.04, blue: 0.06, alpha: 1)

    /// The slot's number filling most of `rect`, centered by its ink. `flipped` for a context
    /// whose y runs down.
    static func digitPath(slot: Int, in rect: CGRect, flipped: Bool) -> CGPath {
        let font = NSFont.systemFont(ofSize: rect.height * 0.92, weight: .heavy) as CTFont
        var character = UniChar(UInt8(ascii: "1")) + UniChar(max(0, min(slot, HotCuePalette.slotCount - 1)))
        var glyph = CGGlyph()
        guard CTFontGetGlyphsForCharacters(font, &character, &glyph, 1),
              let outline = CTFontCreatePathForGlyph(font, glyph, nil) else { return CGMutablePath() }
        let ink = outline.boundingBoxOfPath
        var transform = CGAffineTransform(translationX: rect.midX, y: rect.midY)
            .scaledBy(x: 1, y: flipped ? -1 : 1)
            .translatedBy(x: -ink.midX, y: -ink.midY)
        return outline.copy(using: &transform) ?? outline
    }

    /// The eight numbers side by side, `side` pixels square each, as coverage for a Metal
    /// texture: rows from the top, one byte a pixel.
    static func digitAtlas(side: Int) -> [UInt8]? {
        let width = side * HotCuePalette.slotCount
        var pixels = [UInt8](repeating: 0, count: width * side)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: side,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.setFillColor(gray: 1, alpha: 1)
            for slot in 0..<HotCuePalette.slotCount {
                context.addPath(digitPath(slot: slot, in: CGRect(x: slot * side, y: 0, width: side, height: side),
                                          flipped: false))
                context.fillPath()
            }
            return true
        }
        return drawn ? pixels : nil
    }
}
