import AppKit

/// Cache complete attributed strings, rather than assembling one run per character
/// whenever a result row is drawn.
@MainActor
enum PlaylistSearchHighlight {
    static let matchAttributes: [NSAttributedString.Key: Any] = [
        .foregroundColor: NSColor.black,
        // SwiftUI's `.yellow` is the system yellow.
        .backgroundColor: NSColor.systemYellow,
    ]

    private final class Value {
        let text: NSAttributedString
        init(_ text: NSAttributedString) { self.text = text }
    }

    private static let cache: NSCache<NSString, Value> = {
        let cache = NSCache<NSString, Value>()
        cache.countLimit = 5_000
        return cache
    }()
    private static var cachedTokens: [String] = []

    /// `source` (or the `displayRange` part of it) with the search matches highlighted.
    /// `style` names `attributes`, which are applied to the whole text; it keys the cache.
    static func text(_ source: String, tokens: [String], convertFullWidth: Bool,
                     displayRange: NSRange? = nil, uppercase: Bool = false,
                     alreadyNormalized: Bool = false,
                     style: String = "", attributes: [NSAttributedString.Key: Any] = [:]) -> NSAttributedString {
        if cachedTokens != tokens {
            cachedTokens = tokens
            cache.removeAllObjects()
        }
        let sourceString = source as NSString
        let visible = displayRange ?? NSRange(location: 0, length: sourceString.length)
        let key = "\(style):\(alreadyNormalized):\(convertFullWidth):\(uppercase):\(visible.location):\(visible.length):\(source)" as NSString
        if let value = cache.object(forKey: key) { return value.text }
        let original = sourceString.substring(with: visible)
        let display = uppercase ? original.uppercased() : original
        let result = NSMutableAttributedString(string: display, attributes: attributes)
        let length = (display as NSString).length
        let matches = PlaylistSearchEngine.highlightRanges(in: source, tokens: tokens,
                                                           convertFullWidth: convertFullWidth, alreadyNormalized: alreadyNormalized)
        for match in matches {
            let intersection = NSIntersectionRange(match, visible)
            guard intersection.length > 0 else { continue }
            var range = NSRange(location: intersection.location - visible.location, length: intersection.length)
            if uppercase {
                let string = original as NSString
                let prefix = string.substring(to: range.location).uppercased()
                let matched = string.substring(with: range).uppercased()
                range = NSRange(location: prefix.utf16.count, length: matched.utf16.count)
            }
            guard NSMaxRange(range) <= length else { continue }
            result.addAttributes(matchAttributes, range: range)
        }
        cache.setObject(Value(result), forKey: key)
        return result
    }

    /// The highlighted parts of `text`, joined; tests use it.
    static func highlightedText(_ text: NSAttributedString) -> String {
        var parts: [String] = []
        text.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if (value as? NSColor) == .systemYellow { parts.append((text.string as NSString).substring(with: range)) }
        }
        return parts.joined()
    }
}
