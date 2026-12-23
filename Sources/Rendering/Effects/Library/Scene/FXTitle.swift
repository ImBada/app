import AppKit
import CoreText
import Metal

extension FXDefinition {
    /// A text in any font on the Mac, still, in letters that light the picture around them.
    static let title = FXDefinition(
        id: "title", displayName: "Title", category: .scene, parameters: [
            FXParameter(id: "text", kind: .text(default: "TITLE"), label: "Text", takesLineBreaks: true),
            FXParameter(id: "font", kind: .font(default: "System-Black"), label: "Font"),
            FXParameter(id: "center", kind: .point(default: SIMD2(0.5, 0.5)), label: "Center"),
            // The height of its capitals.
            FXParameter(id: "size", kind: .slider(range: 0.03...0.8, default: 0.14), label: "Size", format: .percent),
            FXParameter(id: "color", kind: .color(default: SIMD4(1, 1, 1, 1)), label: "Color", takesAlpha: true),
            // Around the letters, which stay as they are. All the way up it is a quarter of a cap height wide.
            FXParameter(id: "outline", kind: .slider(range: 0...1, default: 0), label: "Outline", format: .percent),
            FXParameter(id: "outlineColor", kind: .color(default: SIMD4(0, 0, 0, 1)), label: "Outline color", takesAlpha: true),
            FXParameter(id: "glow", kind: .slider(range: 0...1, default: 0.5), label: "Glow", format: .percent),
            FXParameter(id: "dim", kind: .slider(range: 0...1, default: 0), label: "Background dim", format: .percent)
        ], fragment: "fxTitle", drawsAlone: true,
        textLookup: FXTextLookup(parameter: "text", font: "font") {
            try FXCountdownShapes.texture(of: FXTitleShapes.sheet($0), device: $1)
        }
    )
}

/// The letters Title draws, as a distance field (`FXDistanceField`) just large enough for them, in
/// cap heights. Below it comes the same field for their light, softened and at a quarter of the
/// size: the distance has a crease wherever two letters are equally far, which would show in the
/// light as a seam. A last row of texels starts with the texels in a cap height, where the field's
/// center is from the text's, x and y up, and the field's height (FXTitle.metal). The text's own
/// center is halfway from the top of the first line's capitals to the last baseline, so it stays
/// put whatever letters are typed.
enum FXTitleShapes {
    /// A longer line is broken between words: 90% of a 16:9 frame at the default size. It does not
    /// follow Size, so the lines stay as they are while that moves.
    static let maxLineWidth: CGFloat = 11.4
    /// Around the ink, so the outline and the light start out from the letters' own shape.
    private static let margin: CGFloat = 0.5
    /// How far the light's field is softened, in cap heights, and how much smaller it is (the
    /// shader's `titleLightDivisor`).
    private static let softness: CGFloat = 0.06
    static let lightDivisor = 4
    /// The field's most texels, and the most in a cap height.
    private static let width: CGFloat = 2400
    private static let height: CGFloat = 1350
    private static let capTexels: CGFloat = 320
    /// The size lines are laid out at.
    private static let points: CGFloat = 100

    static func sheet(_ text: FXText) -> FXDistanceField {
        let (lines, box) = layout(text)
        guard !lines.isEmpty else {
            // Without ink every distance is the same.
            return framed(FXDistanceField(width: 4, height: 1) { _ in }, scale: 1, center: .zero)
        }
        let area = box.insetBy(dx: -margin, dy: -margin)
        // A whole number, which a half float holds exactly.
        let scale = max(1, min(capTexels, width / area.width, height / area.height).rounded(.down))
        let size = CGSize(width: max(4, (area.width * scale).rounded(.up)), height: (area.height * scale).rounded(.up))
        var field = FXDistanceField(width: Int(size.width), height: Int(size.height)) { context in
            context.translateBy(x: size.width / 2 - area.midX * scale, y: size.height / 2 - area.midY * scale)
            for line in lines {
                context.saveGState()
                context.translateBy(x: line.origin.x * scale, y: line.origin.y * scale)
                context.scaleBy(x: line.unit * scale, y: line.unit * scale)
                context.textPosition = .zero
                CTLineDraw(line.line, context)
                context.restoreGState()
            }
        }
        field.scale(by: 1 / Float(scale))
        return framed(field, scale: scale, center: CGPoint(x: area.midX, y: area.midY))
    }

    private static func framed(_ field: FXDistanceField, scale: CGFloat, center: CGPoint) -> FXDistanceField {
        var light = field.reduced(by: lightDivisor)
        light.soften(radius: max(1, Int((softness * scale).rounded()) / lightDivisor))
        var sheet = FXDistanceField(width: field.width, height: field.height + light.height + 1)
        sheet.place(field, x: 0, y: 0)
        sheet.place(light, x: 0, y: field.height)
        for (x, value) in [scale, center.x, center.y, CGFloat(field.height)].enumerated() {
            sheet.set(Float(value), x: x, y: sheet.height - 1)
        }
        return sheet
    }

    /// A line of the text and its baseline's start from the text's center, in cap heights.
    struct Line {
        let string: String
        let line: CTLine
        let origin: CGPoint
        /// Cap heights in one of the line's points.
        let unit: CGFloat
    }

    /// The lines, centered on each other, and the box of all their ink.
    static func layout(_ text: FXText) -> (lines: [Line], box: CGRect) {
        guard text.string.contains(where: { !$0.isWhitespace }) else { return ([], .null) }
        let font = FXFont.font(text.font, size: points) ?? FXFont.substitute(size: points)
        // Some fonts, such as symbol fonts, state none, or one that is far off.
        let cap = (0.3...1.2).contains(font.capHeight / points) ? font.capHeight : 0.7 * points
        func line(_ string: String) -> CTLine {
            CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
                .font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
            ]))
        }
        func width(_ string: String) -> CGFloat { CGFloat(CTLineGetTypographicBounds(line(string), nil, nil, nil)) }

        var strings = text.string.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).flatMap {
            broken(String($0), maxWidth: maxLineWidth * cap, width: width)
        }
        while strings.first?.isEmpty == true { strings.removeFirst() }
        while strings.last?.isEmpty == true { strings.removeLast() }

        var lines: [Line] = []
        var box = CGRect.null
        var baseline: CGFloat = 0
        var descent: CGFloat = 0
        for string in strings {
            let made = line(string)
            var above: CGFloat = 0, below: CGFloat = 0
            let width = CGFloat(CTLineGetTypographicBounds(made, &above, &below, nil))
            if string.isEmpty { (above, below) = (font.ascender, -font.descender) }
            if !lines.isEmpty { baseline -= descent + above }
            descent = below
            let origin = CGPoint(x: -width / 2, y: baseline)
            lines.append(Line(string: string, line: made, origin: origin, unit: 1 / cap))
            // Letters of some fonts reach far out of their line, and emoji have no outline.
            box = box.union(CGRect(x: origin.x, y: baseline - below, width: width, height: above + below))
            let ink = CTLineGetBoundsWithOptions(made, .useGlyphPathBounds)
            if !ink.isNull, !ink.isInfinite, !ink.isEmpty { box = box.union(ink.offsetBy(dx: origin.x, dy: origin.y)) }
        }
        // From the first baseline to the text's center, and from points to cap heights.
        let middle = (cap + baseline) / 2
        lines = lines.map {
            Line(string: $0.string, line: $0.line, origin: CGPoint(x: $0.origin.x / cap, y: ($0.origin.y - middle) / cap),
                 unit: $0.unit)
        }
        box = CGRect(x: box.minX / cap, y: (box.minY - middle) / cap, width: box.width / cap, height: box.height / cap)
        return (lines, box)
    }

    /// Breaks a line wider than `maxWidth` into as few as it takes, all about as long as each other.
    private static func broken(_ string: String, maxWidth: CGFloat, width: (String) -> CGFloat) -> [String] {
        struct Piece {
            let string: String
            let width: CGFloat
            let follows: Bool
        }
        let words = string.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [""] }
        let whole = words.joined(separator: " ")
        guard width(whole) > maxWidth else { return [whole] }
        let pieces = words.flatMap { word -> [Piece] in
            let wide = width(word)
            // Only text without spaces, such as Japanese, is broken inside a word.
            let parts = wide > maxWidth ? lineBreakUnits(word) : [word]
            guard parts.count > 1 else { return [Piece(string: word, width: wide, follows: false)] }
            return parts.enumerated().map { Piece(string: $1, width: width($1), follows: $0 > 0) }
        }
        let space = width(" ")
        // From the piece a line starts with to the one it ends before.
        func span(_ range: Range<Int>) -> CGFloat {
            range.dropFirst().reduce(pieces[range.lowerBound].width) {
                $0 + pieces[$1].width + (pieces[$1].follows ? 0 : space)
            }
        }
        // For each piece, the lines from it to the end: the fewest, then the ones whose squared
        // widths add up to the least, which are the most alike.
        var best: [(lines: Int, squares: CGFloat, end: Int)] = Array(repeating: (0, 0, 0), count: pieces.count + 1)
        for start in pieces.indices.reversed() {
            best[start].lines = .max
            for end in start + 1...pieces.count {
                let wide = span(start..<end)
                guard wide <= maxWidth || end == start + 1 else { break }
                let candidate = (lines: best[end].lines + 1, squares: best[end].squares + wide * wide, end: end)
                if (candidate.lines, candidate.squares) < (best[start].lines, best[start].squares) { best[start] = candidate }
            }
        }
        var lines: [String] = []
        var start = 0
        while start < pieces.count {
            let line = pieces[start..<best[start].end]
            lines.append(line.dropFirst().reduce(line.first!.string) { $0 + ($1.follows ? "" : " ") + $1.string })
            start = best[start].end
        }
        return lines
    }

    /// The parts of a word that a line can end after.
    private static func lineBreakUnits(_ word: String) -> [String] {
        let string = word as NSString
        let all = CFRange(location: 0, length: string.length)
        guard let tokenizer = CFStringTokenizerCreate(nil, string, all, kCFStringTokenizerUnitLineBreak, nil) else { return [word] }
        var units: [String] = []
        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            units.append(string.substring(with: NSRange(location: range.location, length: range.length)))
        }
        return units.joined() == word ? units : [word]
    }
}
