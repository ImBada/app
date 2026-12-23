import AppKit

/// The fonts an effect's text can use, by the names presets keep: PostScript names, and names of
/// our own for the system font's styles, whose real ones are private and change with macOS. All of
/// it is safe on any thread. Reading a font for the first time can take over 100 ms, so none of it
/// belongs on the main or a render thread.
enum FXFont {
    static let systemFamily = "System"
    /// Lightest first.
    static let systemStyles: [(name: String, title: String, weight: NSFont.Weight)] = [
        ("System-Light", "Light", .light), ("System-Regular", "Regular", .regular), ("System-Medium", "Medium", .medium),
        ("System-Semibold", "Semibold", .semibold), ("System-Bold", "Bold", .bold), ("System-Heavy", "Heavy", .heavy),
        ("System-Black", "Black", .black), (expandedBlack, "Expanded Black", .black)
    ]
    /// What the effects that show numbers are set in by default.
    static let expandedBlack = "System-ExpandedBlack"

    /// Nil when this Mac has no such font, as with a preset from another one.
    static func font(_ name: String, size: CGFloat) -> NSFont? {
        if name == expandedBlack { return expandedBlack(size: size) }
        if let style = systemStyles.first(where: { $0.name == name }) {
            return .systemFont(ofSize: size, weight: style.weight)
        }
        return NSFont(name: name, size: size)
    }

    /// The system font at weight 900 and width 125%, between the widths `NSFont.Width`
    /// names. Characters it lacks, such as Hangul, come from the system's
    /// fallback fonts at the same weight.
    private static func expandedBlack(size: CGFloat) -> NSFont {
        let black = NSFont.systemFont(ofSize: size, weight: .black)
        // 'wght' and 'wdth'.
        let axes: [NSNumber: NSNumber] = [0x7767_6874: 900, 0x7764_7468: 125]
        return NSFont(descriptor: black.fontDescriptor.addingAttributes([.variation: axes]), size: size) ?? black
    }

    /// The font with digits as tall as its capitals, if it has them. In some, such as Hoefler Text,
    /// the usual ones reach above and below each other.
    static func lining(_ font: NSFont) -> NSFont {
        let feature: [NSFontDescriptor.FeatureKey: Int] = [.typeIdentifier: kNumberCaseType, .selectorIdentifier: kUpperCaseNumbersSelector]
        return NSFont(descriptor: font.fontDescriptor.addingAttributes([.featureSettings: [feature]]), size: font.pointSize) ?? font
    }

    /// What a font this Mac lacks is drawn in.
    static func substitute(size: CGFloat) -> NSFont { .systemFont(ofSize: size, weight: .black) }
}
