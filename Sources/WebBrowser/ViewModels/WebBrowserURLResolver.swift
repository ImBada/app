import Foundation

/// Normalizes address bar input (full URLs, bare hostnames, localhost, or search terms).
enum WebBrowserURLResolver {
    static let defaultHomeURL = URL(string: "https://www.youtube.com")!
    static let homePageDefaultsKey = "webBrowserHomePage"

    /// The page a new tab opens: the home page set in Settings, or `defaultHomeURL`.
    static var homeURL: URL {
        homeURL(from: UserDefaults.standard.string(forKey: homePageDefaultsKey))
    }

    /// Resolves a stored home page. Anything that is not a web address falls back to `defaultHomeURL`.
    static func homeURL(from stored: String?) -> URL {
        guard let stored, let url = resolveWebAddress(stored) else { return defaultHomeURL }
        return url
    }

    static func resolve(_ rawInput: String) -> URL? {
        if let url = resolveWebAddress(rawInput) {
            return url
        }
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var components = URLComponents(string: "https://www.google.com/search")
        components?.queryItems = [URLQueryItem(name: "q", value: trimmed)]
        return components?.url
    }

    /// Like `resolve`, but only for input that is already a web address (an http/https URL, a
    /// bare host with a dot, or a local address). Returns nil instead of building a search URL.
    static func resolveWebAddress(_ rawInput: String) -> URL? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let lower = trimmed.split(separator: ":", maxSplits: 1).first?.lowercased(),
           (lower == "http" || lower == "https"),
           trimmed.lowercased().hasPrefix("\(lower)://"),
           let url = URL(string: trimmed),
           url.host != nil {
            return url
        }

        if !trimmed.contains(where: { $0.isWhitespace }) {
            let isLocalHost = trimmed == "localhost"
                || trimmed.hasPrefix("localhost:")
                || trimmed.hasPrefix("localhost/")
                || trimmed.hasPrefix("127.0.0.1")
                || trimmed.hasPrefix("192.168.")
                || trimmed.hasPrefix("10.")

            if isLocalHost, let url = URL(string: "http://\(trimmed)"), url.host != nil {
                return url
            }

            if trimmed.contains("."), let url = URL(string: "https://\(trimmed)"), url.host != nil {
                return url
            }
        }
        return nil
    }

    /// The address bar text shown while it is not being edited, Chrome style: an http(s) URL loses
    /// its scheme, a leading "www." and a lone trailing slash. Any other text is returned unchanged.
    static func displayString(for text: String) -> String {
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              let schemeEnd = text.range(of: "://") else {
            return text
        }
        var display = text[schemeEnd.upperBound...]
        if host.hasPrefix("www."), host.dropFirst(4).contains("."), display.lowercased().hasPrefix("www.") {
            display = display.dropFirst(4)
        }
        if display.hasSuffix("/"), !display.dropLast().contains(where: { "/?#".contains($0) }) {
            display = display.dropLast()
        }
        return String(display)
    }

    /// Same page ignoring a fragment and a trailing slash, so a restored
    /// `https://www.youtube.com/` matches the home page `https://www.youtube.com`.
    static func isSamePage(_ lhs: URL, _ rhs: URL) -> Bool {
        func key(_ url: URL) -> String? {
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                return nil
            }
            components.fragment = nil
            components.scheme = components.scheme?.lowercased()
            components.host = components.host?.lowercased()
            while components.path.hasSuffix("/") {
                components.path.removeLast()
            }
            return components.string
        }
        guard let left = key(lhs) else { return false }
        return left == key(rhs)
    }
}
