import Foundation

/// Normalizes address bar input (full URLs, bare hostnames, localhost, or search terms).
enum WebBrowserURLResolver {
    static let defaultHomeURL = URL(string: "https://www.youtube.com")!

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
}
