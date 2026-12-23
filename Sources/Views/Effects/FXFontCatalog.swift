import AppKit
import CoreText

struct FXFontFamily: Equatable, Sendable {
    let name: String
    /// In the system's language, such as "나눔고딕" for "NanumGothic".
    let title: String

    static let system = FXFontFamily(name: FXFont.systemFamily, title: FXFont.systemFamily)

    /// By either name.
    func matches(_ query: String) -> Bool {
        title.range(of: query, options: FXPicker.matching) != nil || name.range(of: query, options: FXPicker.matching) != nil
    }
}

struct FXFontStyle: Equatable, Sendable {
    /// The value of a font parameter (`FXFont`).
    let name: String
    let title: String
    /// As in `kCTFontTraitsAttribute`: 0 is regular.
    var weight: CGFloat = 0
    var width: CGFloat = 0
    var slant: CGFloat = 0

    /// By any amount, which differs from family to family.
    private var isSlanted: Bool { abs(slant) > 0.01 }

    /// How unlike another family's style it is. Slanted and upright are furthest apart.
    func distance(to other: FXFontStyle) -> CGFloat {
        abs(weight - other.weight) + 2 * abs(width - other.width) + (isSlanted == other.isSlanted ? 0 : 1)
    }
}

/// What the font controls show of the Mac's fonts. With a thousand fonts, their names in the
/// system's language take 0.3–1 s to read, and drawing each in itself several seconds, so all of
/// it is read off the main thread: the families as soon as an effect with a font shows, the rest
/// one family at a time when it is needed. Nothing here waits.
@MainActor
final class FXFontCatalog {
    static let shared = FXFontCatalog()

    /// A font's family and that family's styles.
    struct Info: Equatable, Sendable {
        let family: FXFontFamily
        let styles: [FXFontStyle]
    }

    /// Empty until they are read. The system font first, then by title.
    private(set) var families: [FXFontFamily] = []
    private var waiting: [([FXFontFamily]) -> Void] = []
    /// By font name. An empty one is a font this Mac lacks.
    private var infos: [String: Info?] = [:]
    private var infosWaiting: [String: [(Info?) -> Void]] = [:]
    private nonisolated static let queue = DispatchQueue(label: "com.bada.VJDeck.fx-fonts", qos: .userInitiated,
                                                         attributes: .concurrent)

    /// Reads the families unless they are known.
    func prepare() {
        if families.isEmpty, waiting.isEmpty { reload { _ in } }
    }

    /// Reads the families again, as fonts come and go while VJDeck runs. Until `ready`, `families`
    /// holds the ones read before.
    func reload(_ ready: @escaping ([FXFontFamily]) -> Void) {
        waiting.append(ready)
        guard waiting.count == 1 else { return }
        Self.queue.async {
            let families = Self.readFamilies()
            Task { @MainActor in
                self.families = families
                // One that was missing may be there now.
                self.infos = self.infos.filter { $0.value != nil }
                let callbacks = self.waiting
                self.waiting = []
                for ready in callbacks { ready(families) }
            }
        }
    }

    /// Calls `ready` with a font's family and styles, or nil when this Mac lacks it: at once if it
    /// was read before.
    func info(of name: String, _ ready: @escaping (Info?) -> Void) {
        if let known = infos[name] { return ready(known) }
        infosWaiting[name, default: []].append(ready)
        guard infosWaiting[name]?.count == 1 else { return }
        Self.queue.async {
            let info = Self.readInfo(of: name)
            Task { @MainActor in
                self.infos[name] = .some(info)
                for ready in self.infosWaiting.removeValue(forKey: name) ?? [] { ready(info) }
            }
        }
    }

    /// Calls `ready` with the family's style closest to `style`, nil if the family is gone.
    func style(in family: FXFontFamily, closestTo style: FXFontStyle?, _ ready: @escaping (FXFontStyle?) -> Void) {
        Self.queue.async {
            let closest = Self.style(in: Self.readStyles(of: family.name), closestTo: style)
            Task { @MainActor in ready(closest) }
        }
    }

    // MARK: Reading, on any thread but the main one

    nonisolated static func readFamilies() -> [FXFontFamily] {
        let names = CTFontManagerCopyAvailableFontFamilyNames() as? [String] ?? []
        let all = Set(names)
        let families = names.compactMap { name -> FXFontFamily? in
            // Private ones.
            guard !name.hasPrefix(".") else { return nil }
            let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: name] as CFDictionary)
            let title = CTFontDescriptorCopyLocalizedAttribute(descriptor, kCTFontFamilyNameAttribute, nil) as? String
            return FXFontFamily(name: name, title: Self.title(title, of: name, among: all))
        }
        return [.system] + families.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    nonisolated static func readInfo(of name: String) -> Info? {
        if FXFont.systemStyles.contains(where: { $0.name == name }) {
            return Info(family: .system, styles: readStyles(of: FXFont.systemFamily))
        }
        guard let font = FXFont.font(name, size: 12), let family = font.familyName else { return nil }
        let title = CTFontCopyLocalizedName(font, kCTFontFamilyNameKey, nil) as String?
        var styles = readStyles(of: family)
        // One the family does not list still shows as chosen.
        if !styles.contains(where: { $0.name == name }) { styles.append(FXFontStyle(name: name, title: name)) }
        let names = Set(CTFontManagerCopyAvailableFontFamilyNames() as? [String] ?? [])
        return Info(family: FXFontFamily(name: family, title: Self.title(title, of: family, among: names)), styles: styles)
    }

    /// A family's name in the system's language, unless that is another family's name: Arial Black
    /// and Arial Narrow both say "Arial" there.
    private nonisolated static func title(_ localized: String?, of name: String, among names: Set<String>) -> String {
        guard let localized, !localized.isEmpty, localized == name || !names.contains(localized) else { return name }
        return localized
    }

    /// The narrow ones first, then the light ones, each upright before slanted.
    nonisolated static func readStyles(of family: String) -> [FXFontStyle] {
        if family == FXFont.systemFamily {
            return FXFont.systemStyles.map {
                FXFontStyle(name: $0.name, title: $0.title, weight: $0.weight.rawValue, width: $0.name == FXFont.expandedBlack ? 0.2 : 0)
            }
        }
        let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: family] as CFDictionary)
        let found = CTFontDescriptorCreateMatchingFontDescriptors(descriptor, [kCTFontFamilyNameAttribute] as NSSet as CFSet)
            as? [CTFontDescriptor] ?? []
        var names = Set<String>()
        return found.compactMap { member -> FXFontStyle? in
            // The same font can be installed twice.
            guard let name = CTFontDescriptorCopyAttribute(member, kCTFontNameAttribute) as? String,
                  names.insert(name).inserted else { return nil }
            let traits = CTFontDescriptorCopyAttribute(member, kCTFontTraitsAttribute) as? [CFString: Any] ?? [:]
            func trait(_ key: CFString) -> CGFloat { (traits[key] as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0 }
            let title = CTFontDescriptorCopyAttribute(member, kCTFontStyleNameAttribute) as? String
            return FXFontStyle(name: name, title: title.flatMap { $0.isEmpty ? nil : $0 } ?? name, weight: trait(kCTFontWeightTrait),
                               width: trait(kCTFontWidthTrait), slant: trait(kCTFontSlantTrait))
        }.sorted { ($0.width, $0.weight, abs($0.slant), $0.name) < ($1.width, $1.weight, abs($1.slant), $1.name) }
    }

    nonisolated static func style(in styles: [FXFontStyle], closestTo style: FXFontStyle?) -> FXFontStyle? {
        let style = style ?? FXFontStyle(name: "", title: "")
        // Back in its own family, where others can be just like it.
        if let same = styles.first(where: { $0.name == style.name }) { return same }
        return styles.min { $0.distance(to: style) < $1.distance(to: style) }
    }
}

/// The picker's samples: the effect's own text in each family's font. A background queue draws
/// the ones asked for last, one at a time, so scrolling past a thousand fonts draws only those it
/// stops at.
final class FXFontSamples: @unchecked Sendable {
    private let text: String
    /// Each family shows the style that choosing it would take.
    private let style: FXFontStyle?
    private let size: CGSize
    private let scale: CGFloat
    private let ready: @MainActor (String) -> Void
    private let lock = NSLock()
    private var wanted: [String] = []
    private var isDrawing = false
    /// Some screens of samples. The others are drawn again when they come back.
    private let images = NSCache<NSString, CGImage>()
    private static let queue = DispatchQueue(label: "com.bada.VJDeck.fx-font-samples", qos: .userInitiated)
    private static let maxLength = 24
    #if VJDECK_TESTING
    /// How many were drawn.
    private(set) var drawn = 0
    #endif

    /// `ready` runs on the main thread with a family whose sample is there now.
    init(text: String, style: FXFontStyle?, size: CGSize, scale: CGFloat, ready: @escaping @MainActor (String) -> Void) {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        self.text = line.isEmpty ? "Title 123" : String(line.prefix(Self.maxLength))
        self.style = style
        self.size = size
        self.scale = scale
        self.ready = ready
        images.countLimit = 160
    }

    func image(of family: String) -> CGImage? { images.object(forKey: family as NSString) }

    /// The families whose samples are to be drawn, first one first, in place of any asked for before.
    func want(_ families: [String]) {
        lock.withLock {
            wanted = families.filter { image(of: $0) == nil }
            guard !wanted.isEmpty, !isDrawing else { return }
            isDrawing = true
            Self.queue.async { [weak self] in self?.run() }
        }
    }

    private func run() {
        while let family = lock.withLock({ () -> String? in
            isDrawing = !wanted.isEmpty
            return wanted.isEmpty ? nil : wanted.removeFirst()
        }) {
            autoreleasepool {
                guard let image = draw(family) else { return }
                images.setObject(image, forKey: family as NSString)
                #if VJDECK_TESTING
                lock.withLock { drawn += 1 }
                #endif
                let ready = self.ready
                DispatchQueue.main.async { ready(family) }
            }
        }
    }

    private func draw(_ family: String) -> CGImage? {
        guard let style = FXFontCatalog.style(in: FXFontCatalog.readStyles(of: family), closestTo: style),
              let base = FXFont.font(style.name, size: 100) else { return nil }
        let width = Int(size.width * scale), height = Int(size.height * scale)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                                          | CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        // Capitals of one height, unless that makes the font too tall for the row.
        let cap = max(base.capHeight / 100, 0.3), tall = max((base.ascender - base.descender) / 100, 0.5)
        let points = min(0.42 * size.height / cap, 1.15 * size.height / tall)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .font: NSFont(descriptor: base.fontDescriptor, size: points) ?? base,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 0.88)
        ]))
        context.scaleBy(x: scale, y: scale)
        context.textPosition = CGPoint(x: 2, y: (size.height - min(cap, 1) * points) / 2)
        CTLineDraw(line, context)
        return context.makeImage()
    }
}
