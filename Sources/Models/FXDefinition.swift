import Foundation

/// Distances and positions are fractions of the full image dimensions, including
/// when a shader runs at reduced resolution. Each parameter fills one uniform slot,
/// in definition order, which the effect's shader reads as the field named by its ID.
struct FXParameter: Sendable {
    enum Kind: Sendable {
        case slider(range: ClosedRange<Float>, default: Float)
        case toggle(default: Bool)
        case dropdown(options: [String], default: String)
        case color(default: SIMD4<Float>)
        case point(default: SIMD2<Float>)
        /// One line. Its slot stays zero: the effect draws it from a texture
        /// (`FXDefinition.textLookup`). Not mappable, and no automation moves it.
        case text(default: String)
        /// A time of day, in seconds after midnight. Its value is a text (`timeText(_:)`). Not
        /// mappable, and no automation moves it.
        case time(default: Int)
        /// The font of the effect's text or numbers (`FXTextLookup.font`, `FXGlyphLookup.font`), a PostScript name or one of
        /// `FXFont.systemStyles`. Its value is a text, and its slot stays zero. Not mappable, and
        /// no automation moves it.
        case font(default: String)
        /// The address of a web page the effect shows (`FXDefinition.webPage`), or empty. Its value is
        /// a text, and its slot stays zero. Not mappable, and no automation moves it, nor the two below.
        case page(default: String)
        /// The size of the browser window that page is laid out for, whole CSS pixels each way
        /// (`FXWebPage.sides`). Its value is a point.
        case pageSize(default: SIMD2<Float>)
        /// CSS added to that page. Its value is a text, and its slot stays zero.
        case css(default: String)
    }

    enum ValueFormat: Sendable {
        case decimal, degrees, integer, percent, hertz
        /// One decimal, for fractions up to 10% such as radii.
        case finePercent
        /// One decimal, for small per-frame angles.
        case fineDegrees
        /// Seconds shown as whole milliseconds.
        case milliseconds
        /// Whole seconds.
        case seconds

        /// Its slider sets, and mappings and automations move it by, whole numbers.
        var isWhole: Bool { self == .integer || self == .seconds }

        func text(_ value: Float) -> String {
            switch self {
            case .decimal: return String(format: "%.2f", value)
            case .degrees: return "\(Int(value.rounded()))°"
            case .integer: return "\(Int(value.rounded()))"
            case .percent: return "\(Int((value * 100).rounded()))%"
            case .finePercent: return String(format: "%.1f%%", value * 100)
            case .fineDegrees: return String(format: "%.1f°", value)
            case .hertz: return String(format: "%.1f Hz", value)
            case .milliseconds: return "\(Int((value * 1000).rounded())) ms"
            case .seconds: return "\(Int(value.rounded())) s"
            }
        }
    }

    let id: String
    let kind: Kind
    var label: String? = nil
    var format: ValueFormat = .decimal
    /// False for a value a beat automation (`FXAutomation`) must not move: one that sets how an
    /// effect stores frames (`FXFrameHistory`), which the chain sets up for one value, or a rate
    /// shaders multiply the whole clock by (`fxPhase`, `fxTick`), whose phase would jump.
    var automatable = true
    /// Set for a time that can be set in beats instead (`FXBeatSnap`).
    var beats: FXBeatChoices? = nil
    /// For a text whose effect starts a new line where one is typed (Option-Return).
    var takesLineBreaks = false
    /// For a color whose effect draws it as clear as it is. The others ignore its alpha.
    var takesAlpha = false
    /// Set for a point that is the middle of the effect's page: its pad shows the page as a box.
    var box: FXPageBox? = nil
    var displayName: String { label ?? id.capitalized }

    // Resolve missing or incompatible preset values on edit, off the render thread.
    func uniform(_ value: FXValue?) -> SIMD4<Float> {
        switch kind {
        case let .slider(range, fallback):
            var x = fallback
            if case let .slider(v) = value { x = min(max(v, range.lowerBound), range.upperBound) }
            return SIMD4(x, 0, 0, 0)
        case let .toggle(fallback):
            var on = fallback
            if case let .toggle(v) = value { on = v }
            return SIMD4(on ? 1 : 0, 0, 0, 0)
        case let .dropdown(options, fallback):
            var index: Int?
            if case let .dropdown(v) = value { index = options.firstIndex(of: v) }
            return SIMD4(Float(index ?? options.firstIndex(of: fallback) ?? 0), 0, 0, 0)
        case let .color(fallback):
            if case let .color(v) = value { return v }
            return fallback
        case let .point(fallback):
            var point = fallback
            if case let .point(v) = value { point = v }
            return SIMD4(point.x, point.y, 0, 0)
        case .text, .font, .page, .css:
            return .zero
        case let .pageSize(fallback):
            var size = fallback
            if case let .point(v) = value, v.x.isFinite, v.y.isFinite { size = v }
            size = (size.clamped(lowerBound: SIMD2(repeating: Float(FXWebPage.sides.lowerBound)),
                                 upperBound: SIMD2(repeating: Float(FXWebPage.sides.upperBound)))).rounded(.toNearestOrAwayFromZero)
            return SIMD4(size.x, size.y, 0, 0)
        case let .time(fallback):
            var seconds = fallback
            if case let .text(v) = value { seconds = Self.time(v) ?? fallback }
            return SIMD4(Float(seconds), 0, 0, 0)
        }
    }

    /// A typed time of day, in seconds after midnight: hours, minutes and seconds with `:`, `.`,
    /// `,` or a space between, or only digits. What is left out is 0, so "18" is 18:00:00 and "1830"
    /// is 18:30:00. "24:00" is midnight. Nil when it is no time.
    static func time(_ text: String) -> Int? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && ($0.isNumber || ":., ".contains($0)) }) else { return nil }
        var fields = text.split(omittingEmptySubsequences: false) { !$0.isNumber }.map(String.init)
        if fields.count == 1, text.count > 2 {
            guard text.count <= 6 else { return nil }
            // "930" is 09:30.
            let digits = Array(text.count % 2 == 0 ? text : "0" + text)
            fields = stride(from: 0, to: digits.count, by: 2).map { String(digits[$0...$0 + 1]) }
        }
        let values = fields.compactMap { (1...2).contains($0.count) ? Int($0) : nil }
        guard (1...3).contains(fields.count), values.count == fields.count else { return nil }
        let all = values + Array(repeating: 0, count: 3 - values.count)
        guard all[1] < 60, all[2] < 60, all[0] < 24 || all == [24, 0, 0] else { return nil }
        return (all[0] * 3600 + all[1] * 60 + all[2]) % 86_400
    }

    /// "HH:MM:SS".
    static func timeText(_ seconds: Int) -> String {
        [seconds / 3600, seconds / 60 % 60, seconds % 60].map { $0 < 10 ? "0\($0)" : "\($0)" }.joined(separator: ":")
    }

    /// The longest text an effect takes.
    static let maxTextLength = 80

    /// A text's value, resolved like `uniform(_:)`. Nil for other kinds.
    func text(_ value: FXValue?) -> String? {
        guard case let .text(fallback) = kind else { return nil }
        guard case let .text(text) = value else { return fallback }
        return String(text.prefix(Self.maxTextLength))
    }

    /// A font's value, resolved like `uniform(_:)`. Nil for other kinds. The Mac may lack it.
    func font(_ value: FXValue?) -> String? {
        guard case let .font(fallback) = kind else { return nil }
        guard case let .text(name) = value else { return fallback }
        return name
    }

    /// The longest address and the longest CSS a page takes.
    static let maxAddressLength = 4096, maxCSSLength = 20_000

    /// A page's address or CSS, resolved like `uniform(_:)`. Nil for other kinds.
    func pageText(_ value: FXValue?) -> String? {
        let fallback: String, limit: Int
        switch kind {
        case .page(let address): (fallback, limit) = (address, Self.maxAddressLength)
        case .css(let css): (fallback, limit) = (css, Self.maxCSSLength)
        default: return nil
        }
        guard case let .text(text) = value else { return fallback }
        return String(text.prefix(limit))
    }
}

enum FXValue: Codable, Equatable, Sendable {
    case slider(Float)
    case toggle(Bool)
    case dropdown(String)
    case color(SIMD4<Float>)
    case point(SIMD2<Float>)
    case text(String)
}

/// An effect's resolved values, read by parameter ID, for the definition's conditions
/// (`identityWhen` and the others). `FXChain` builds them when a chain changes, off
/// the render thread.
struct FXParameterValues: Sendable {
    let parameters: [FXParameter]
    let uniforms: FXUniforms

    /// The parameter's slot: x for sliders, toggles (0 or 1) and dropdowns (the
    /// option's index), xy for points, all four for colors.
    subscript(id: String) -> SIMD4<Float> {
        guard let index = parameters.firstIndex(where: { $0.id == id }) else {
            assertionFailure("No parameter \"\(id)\" among \(parameters.map(\.id))")
            return .zero
        }
        return withUnsafeBytes(of: uniforms.parameters) {
            $0.load(fromByteOffset: index * MemoryLayout<SIMD4<Float>>.stride, as: SIMD4<Float>.self)
        }
    }

    func float(_ id: String) -> Float { self[id].x }

    func point(_ id: String) -> SIMD2<Float> {
        let slot = self[id]
        return SIMD2(slot.x, slot.y)
    }
}

/// What an effect writes (`FXDefinition.textLookup`).
struct FXText: Equatable, Sendable {
    var string: String
    /// Empty for an effect without a font parameter.
    var font = ""
}

/// How the picker shows an animated effect: `frames` drawn over `duration`
/// seconds, looped. The loop has no seam when the effect repeats in that time
/// at its preview values. FXPreviewsTests draws it.
struct FXPreviewLoop: Sendable {
    let frames: Int
    let duration: TimeInterval
}

/// How an effect keeps its past inputs. The processor stores the step's input
/// in one of `capacity` slices whenever `interval` seconds have passed since
/// the last one it stored, and the shader picks slices by age (FXFrames,
/// FXCommon.h), so delays are the same at any refresh rate. Frames larger
/// than `FXFrameHistory.maxPixels` are stored at a half or smaller size.
struct FXFrameHistory: Sendable {
    /// At most FX_FRAME_CAPACITY. The processor allocates them all when the
    /// effect first runs, so no slider allocates.
    let capacity: Int
    /// Seconds between stored frames for the resolved values.
    let interval: @Sendable (FXParameterValues) -> TimeInterval
    /// Ages, in seconds, that every pixel reads, at most FX_FRAME_TAPS. The
    /// processor finds the closest stored frame for each once a frame, into
    /// FXFrames.taps, which costs far less than a search per pixel.
    var taps: (@Sendable (FXParameterValues) -> [TimeInterval])? = nil

    /// About 1920 × 1080. A 4K frame is stored at 1920 × 1080, 8.3 MB a slice.
    static let maxPixels = 1920 * 1088
}

/// Each scratch fragment reads the preceding result and writes at 1/divisor
/// resolution, or on a pyramid (see `pyramidTexelWhen`). The final fragment
/// always writes at full resolution and owns wet/dry blending. E.g. Glow
/// extracts → blurs X → blurs Y → composites. The effects themselves, and how
/// to add one, are in Rendering/Effects/Library (FXLibrary.swift).
struct FXDefinition: Sendable {
    enum Category: String, CaseIterable, Sendable {
        case color = "Color"
        case geometry = "Geometry"
        case stylize = "Stylize"
        case blurLight = "Blur · Light"
        case glitchMotion = "Glitch · Motion"
        /// Draws a scene of its own over the picture.
        case scene = "Scene"
    }

    let id: String
    var displayName: String = ""
    var category: Category = .color
    var parameters: [FXParameter] = []
    var scratchFragments: [String] = []
    var divisor = 2
    let fragment: String
    /// Draws something of its own even where there is no picture. A chain with such a step running
    /// draws on an empty deck too, on a transparent canvas (`DeckFXOutput`). The others leave one
    /// as it is (EmptyDeckFXTests).
    var drawsAlone = false
    var needsPreviousFrame = false
    /// Effects that read more than one past input, such as Echo.
    var frames: FXFrameHistory? = nil
    var animated = false
    /// The shader time of this effect counts seconds from the first frame drawn
    /// after the step appears (added, enabled, or Mix raised from 0), instead of
    /// the clock decks and Master share. A strobe can then flash on the frame a
    /// key goes down.
    var timeFromAppearance = false
    /// The shader time of this effect is the Mac's local time of day, in seconds after midnight.
    var timeOfDay = false
    var producesAlpha = false
    /// Replaces `producesAlpha` when set. `FXChain.prepare()` calls it off the render
    /// thread with the resolved (defaulted, clamped) values.
    var producesAlphaWhen: (@Sendable (FXParameterValues) -> Bool)? = nil

    /// For effects that minify their input. When this returns true for the resolved
    /// values, the processor generates the step input's mip levels that frame. Any
    /// effect that sets it makes the processor allocate mipmapped textures when the
    /// chain is set, so crossing the threshold on a slider only switches per-frame
    /// work. Shaders pick an explicit level that is 0 whenever this returns false.
    var mipmappedInputWhen: (@Sendable (FXParameterValues) -> Bool)? = nil

    /// For effects that can enlarge their input, such as Transform's zoom. A
    /// deck chain with one, enabled or not, runs at the source size instead
    /// of Master's (`DeckFXOutput.inputSize`), so a zoom keeps the source's
    /// detail and a slider never changes the input size.
    var magnifies = false

    /// Settings whose wet output is the input itself. With Normal blend the
    /// chain then skips the step. Other blend modes still run it, because they
    /// combine the input with that copy.
    var identityWhen: (@Sendable (FXParameterValues) -> Bool)? = nil

    /// Runs the scratch passes on a mip pyramid, for blurs whose cost would
    /// otherwise grow with the radius. Returns the smallest texel the passes can
    /// work with, as a fraction of the frame height. The first scratch pass writes
    /// level 0, half the frame size, and the processor reduces it level by level
    /// to the finest level whose texels are at least that tall (fxPyramidReduce).
    /// Every later scratch pass writes that level and reads the preceding pass at
    /// the same level, given in FXUniforms.level. The final pass reads it too.
    /// The divisor is ignored. Any effect that sets it makes the processor
    /// allocate the pyramid when the chain is set, so a slider never allocates,
    /// even across levels.
    var pyramidTexelWhen: (@Sendable (FXParameterValues) -> Float)? = nil

    /// Required for, and only for, an `animated` effect (FXLibraryTests).
    var previewLoop: FXPreviewLoop? = nil

    /// A texture the effect's fragments read at index 3, such as ASCII Art's
    /// glyphs. Made once per device with the pipelines, never per frame.
    var lookup: FXLookup? = nil
    /// A texture of the effect's text, which its fragments read at index 6.
    var textLookup: FXTextLookup? = nil
    /// A sheet of characters in a font the user picks, for effects that show numbers. Their
    /// fragments read it at index 3, in place of `lookup`.
    var glyphLookup: FXGlyphLookup? = nil

    /// The text it draws with these values, for effects with a `textLookup`.
    func text(_ values: [String: FXValue]) -> FXText? {
        guard let textLookup,
              let parameter = parameters.first(where: { $0.id == textLookup.parameter }),
              let string = parameter.text(values[parameter.id]) else { return nil }
        let font = parameters.first { $0.id == textLookup.font }.flatMap { $0.font(values[$0.id]) }
        return FXText(string: string, font: font ?? "")
    }

    /// The characters of its `glyphLookup`, in the font these values choose.
    func glyphs(_ values: [String: FXValue]) -> FXText? {
        guard let glyphLookup, let parameter = parameters.first(where: { $0.id == glyphLookup.font }),
              let font = parameter.font(values[parameter.id]) else { return nil }
        return FXText(string: glyphLookup.characters, font: font)
    }

    /// For effects that read another deck's picture (Displace): the deck
    /// number, 1–4, for the resolved values. The final fragment gets that
    /// deck's latest output at texture 5, upright BGRA at its own size, which
    /// it samples by frame UV. On its own deck, a step reads its input there.
    /// With no picture from that deck, the step is skipped.
    var sourceDeckWhen: (@Sendable (FXParameterValues) -> Int)? = nil

    /// For effects that show a web page (Browser Source): the page, for the effect's set values. Nil
    /// while it has no address, and the step is then skipped. The final fragment gets the page's
    /// latest picture at texture 5, premultiplied BGRA with clear parts, which may be larger or
    /// smaller than the page (`FXPageDensity`). Until the page has drawn one the step is skipped too.
    var webPage: (@Sendable (FXInstance) -> FXWebPage.Use?)? = nil

    func parameter(_ id: String) -> FXParameter? { parameters.first { $0.id == id } }

    /// The divisor when the scratch passes use it.
    var scratchDivisor: Int? { scratchFragments.isEmpty || pyramidTexelWhen != nil ? nil : divisor }

    func producesAlpha(for values: FXParameterValues) -> Bool {
        producesAlphaWhen?(values) ?? producesAlpha
    }
}
