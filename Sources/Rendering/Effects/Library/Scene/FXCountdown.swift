import AppKit
import CoreText
import Metal

extension FXDefinition {
    /// Counts down from the frame it appears on, then shows the text with
    /// fireworks and confetti. A preset gives each effect it loads a new
    /// instance, so loading one with a Countdown in it starts the count.
    static let countdown = FXDefinition(
        id: "countdown", displayName: "Countdown", category: .scene, parameters: [
            // Which second it is follows from both, so moving them with the beat would skip seconds.
            FXParameter(id: "length", kind: .slider(range: 3...60, default: 30), label: "Length", format: .seconds,
                        automatable: false),
            FXParameter(id: "bigFrom", kind: .slider(range: 1...20, default: 10), label: "Big from", format: .integer,
                        automatable: false),
            FXParameter(id: "text", kind: .text(default: "HAPPY NEW YEAR"), label: "Text"),
            FXParameter(id: "color", kind: .color(default: SIMD4(1, 74 / 255, 28 / 255, 1)), label: "Color"),
            FXParameter(id: "celebration", kind: .toggle(default: true), label: "Celebration"),
            FXParameter(id: "dim", kind: .slider(range: 0...1, default: 0), label: "Background dim", format: .percent)
        ], scratchFragments: ["fxCountdownSoft"], fragment: "fxCountdown", animated: true, timeFromAppearance: true,
        // The preview shows the last three numbers (FXPreviewsTests), then the text.
        previewLoop: FXPreviewLoop(frames: 48, duration: 4),
        lookup: FXLookup { try FXCountdownShapes.texture(of: FXCountdownShapes.digits(), device: $0) },
        textLookup: FXTextLookup(parameter: "text") { try FXCountdownShapes.texture(of: FXCountdownShapes.text($0), device: $1) }
    )
}

/// The shapes Countdown draws, as distance fields: how far each texel is from
/// the nearest edge, negative inside, so the shader draws them sharp at any
/// size and lights the frame by the distance. One texture holds the digits, five
/// to a row in square cells, in cap heights, and below them one row of texels
/// that starts with their advances (FXGlyphs.h reads it). Another holds the text, laid out in
/// a 16:9 frame, in frame heights.
enum FXCountdownShapes {
    /// The side of a digit's cell in texels, and in cap heights (the shader's `cell`).
    static let cell = 480
    static let cellHeights: CGFloat = 1.7
    static let width = 5 * cell
    /// The text's, 16:9.
    static let height = width * 9 / 16

    enum ShapeError: Error {
        case noTexture
    }

    static func texture(of field: FXDistanceField, device: MTLDevice) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: field.width,
                                                                  height: field.height, mipmapped: false)
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw ShapeError.noTexture }
        field.halfFloats().withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake2D(0, 0, field.width, field.height), mipmapLevel: 0,
                            withBytes: bytes.baseAddress!, bytesPerRow: field.width * 2)
        }
        return texture
    }

    /// The system font at weight 900 and width 125%, between the widths `NSFont.Width`
    /// names. Characters it lacks, such as Hangul, come from the system's
    /// fallback fonts at the same weight.
    private static func font(_ size: CGFloat) -> NSFont {
        let black = NSFont.systemFont(ofSize: size, weight: .black)
        // 'wght' and 'wdth'.
        let axes: [NSNumber: NSNumber] = [0x7767_6874: 900, 0x7764_7468: 125]
        return NSFont(descriptor: black.fontDescriptor.addingAttributes([.variation: axes]), size: size) ?? black
    }

    private static func line(_ string: String, size: CGFloat) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font(size),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
        ]))
    }

    /// The ink's box, from the baseline's start.
    private static func ink(_ line: CTLine) -> CGRect {
        CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    }

    /// The digits, `width` texels wide.
    static func digits() -> FXDistanceField { glyphs("0123456789", cell: cell) }

    /// The characters in the digits' layout, in cells of `cell` texels.
    static func glyphs(_ characters: String, cell: Int) -> FXDistanceField {
        let cap = CGFloat(cell) / cellHeights
        let size = 100 * cap / ink(line("0", size: 100)).height
        let rows = (characters.count + 4) / 5
        var sheet = FXDistanceField(width: 5 * cell, height: rows * cell + 1)
        for (index, character) in characters.enumerated() {
            let glyph = line(String(character), size: size)
            let box = ink(glyph)
            var field = FXDistanceField(width: cell, height: cell) { context in
                context.textPosition = CGPoint(x: CGFloat(cell) / 2 - box.midX, y: CGFloat(cell) / 2 - box.midY)
                CTLineDraw(glyph, context)
            }
            field.scale(by: 1 / Float(cap))
            sheet.place(field, x: index % 5 * cell, y: index / 5 * cell)
            sheet.set(Float(box.width / cap) + 0.07, x: index, y: rows * cell)
        }
        return sheet
    }

    static func text(_ string: String) -> FXDistanceField {
        let words = layout(string)
        // Without ink every distance is the same, so one texel does.
        let width = words.isEmpty ? 1 : width, height = words.isEmpty ? 1 : height
        var field = FXDistanceField(width: width, height: height) { context in
            for word in words {
                let glyphs = line(word.string, size: word.size * CGFloat(height))
                context.textPosition = CGPoint(x: CGFloat(width) / 2 + word.origin.x * CGFloat(height),
                                               y: CGFloat(height) / 2 + word.origin.y * CGFloat(height))
                CTLineDraw(glyphs, context)
            }
        }
        field.scale(by: 1 / Float(height))
        return field
    }

    /// A word's font size, and its baseline's start from the frame's center, in frame heights.
    struct Word {
        let string: String
        let size: CGFloat
        let origin: CGPoint
    }

    /// Breaks the text into up to three lines, each as wide as the widest unless
    /// that makes it more than 1.75 times as tall, and takes the break whose
    /// smallest line comes out largest.
    static func layout(_ string: String) -> [Word] {
        // In cap heights.
        let gap: CGFloat = 0.42, leading: CGFloat = 0.26, tallest: CGFloat = 1.75
        let capHeight = ink(line("H", size: 100)).height
        var words = string.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        // Every break of four words is tried, so the shortest neighbors join first.
        while words.count > 4 {
            let shortest = (0..<words.count - 1).min {
                words[$0].count + words[$0 + 1].count < words[$1].count + words[$1 + 1].count
            }!
            words.replaceSubrange(shortest...shortest + 1, with: [words[shortest] + " " + words[shortest + 1]])
        }
        let boxes = words.map { word in
            let box = ink(line(word, size: 100))
            return CGRect(x: box.minX / capHeight, y: box.minY / capHeight, width: box.width / capHeight,
                          height: box.height / capHeight)
        }

        /// From the lowest to the highest ink of a line's words.
        func inkBox(_ line: ArraySlice<CGRect>) -> CGRect {
            line.reduce(CGRect.null) { $0.union(CGRect(x: 0, y: $1.minY, width: 1, height: $1.height)) }
        }

        struct Candidate {
            var lines: [Range<Int>]
            var widths: [CGFloat]
            var heights: [CGFloat]
            /// Each line's own height, more than its cap height with Hangul or descenders.
            var extents: [CGFloat]
            var fit: CGFloat
            var total: CGFloat
            var smallest: CGFloat { heights.min()! }
            var score: CGFloat { smallest * fit + 0.12 * fit * total }
        }
        var best: Candidate?
        for mask in 0..<(1 << (words.count - 1)) {
            var starts = [0]
            for index in 1..<max(words.count, 1) where mask >> (index - 1) & 1 == 1 { starts.append(index) }
            guard starts.count <= 3 else { continue }
            let lines = starts.indices.map { starts[$0]..<($0 + 1 < starts.count ? starts[$0 + 1] : words.count) }
            let widths = lines.map { range in
                boxes[range].reduce(0) { $0 + $1.width } + gap * CGFloat(range.count - 1)
            }
            let widest = widths.max()!
            let heights = widths.map { min(widest / $0, tallest) }
            let extents = zip(lines, heights).map { range, height in
                // Round capitals reach a little past the cap height.
                height * max(1, inkBox(boxes[range]).height - 0.05)
            }
            let total = extents.reduce(0, +) + leading * CGFloat(lines.count - 1) * heights.min()!
            let fit = min(16 / 9 * 0.80 / widest, 0.74 / total)
            let candidate = Candidate(lines: lines, widths: widths, heights: heights, extents: extents,
                                      fit: fit, total: total)
            if best.map({ candidate.score > $0.score }) ?? true { best = candidate }
        }
        guard let best else { return [] }

        var placed: [Word] = []
        var top = best.total / 2
        for (index, range) in best.lines.enumerated() {
            let scale = best.heights[index]
            // The line's ink is centered in its height, on one baseline.
            let baseline = top - best.extents[index] / 2 - inkBox(boxes[range]).midY * scale
            var x = -best.widths[index] / 2
            for word in range {
                placed.append(Word(string: words[word], size: 100 / capHeight * scale * best.fit,
                                   origin: CGPoint(x: (x - boxes[word].minX) * scale * best.fit, y: baseline * best.fit)))
                x += boxes[word].width + gap
            }
            top -= best.extents[index] + leading * best.smallest
        }
        return placed
    }
}
