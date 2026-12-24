import Foundation

/// A web page that effects show (`FXDefinition.webPage`), as they set it. Effects that set the same
/// one share it (`FXPageModel`).
struct FXWebPage: Equatable, Sendable {
    /// The shortest and longest side of a page, in CSS pixels.
    static let sides = 64...3840

    /// A whole address, such as "https://example.com/chat" or "file:///Users/me/title.html".
    var address: String
    /// The browser window it is laid out for, in CSS pixels.
    var width: Int
    var height: Int
    /// The page's own background is cleared.
    var isTransparent = true
    var css = ""
    /// The effect the page belongs to, for one that loads it anew whenever it turns on: another
    /// effect with the same page must not see it start again.
    var owner: UUID?

    /// What one effect does with its page.
    struct Use: Equatable, Sendable {
        let effect: UUID
        let page: FXWebPage
        let isOn: Bool
        /// Its sound is heard while the effect is on.
        let hasSound: Bool
        /// The parameter that sets how large the page is shown, where 1 just fits in the frame.
        let sizeParameter: String

        func scale(_ values: FXParameterValues) -> Float { values.float(sizeParameter) }
    }
}

/// The parameters that make the box a page's pad shows.
struct FXPageBox: Sendable {
    /// A `pageSize`: the box's shape.
    let pageSize: String
    /// A slider: how large it is, where 1 just fits in the frame.
    let size: String
}

extension FXWebPage {
    /// The whole address of a typed one: a web address with or without "https://", or an HTML file's
    /// path, which may start with "~". Empty for none, nil when it is neither.
    static func address(from typed: String) -> String? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "" }
        if text.hasPrefix("/") || text.hasPrefix("~/") {
            return URL(fileURLWithPath: (text as NSString).expandingTildeInPath).absoluteString
        }
        if text.lowercased().hasPrefix("file:") {
            guard let url = URL(string: text), url.isFileURL, url.path.count > 1 else { return nil }
            return url.absoluteString
        }
        return WebBrowserURLResolver.resolveWebAddress(text)?.absoluteString
    }

    /// The address as the window shows it: a web address without its scheme and a file as its path,
    /// where typing that gives the same address again.
    static func shown(_ address: String) -> String {
        var short = address
        if let url = URL(string: address), url.isFileURL {
            short = (url.path as NSString).abbreviatingWithTildeInPath
        } else if let scheme = address.range(of: "://") {
            short = String(address[scheme.upperBound...])
        }
        return Self.address(from: short) == address ? short : address
    }

    /// Runs in the page as it starts and once it has loaded, and again when a style changes: adds
    /// the CSS after the page's own. Where the page's security policy turns such an element away,
    /// a constructed sheet takes its place, which cannot import others.
    var script: String {
        let clear = "html, body { background: transparent !important; }\n"
        let style = (isTransparent ? clear : "") + css
        let encoded = (try? JSONEncoder().encode(style)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
        return """
        (css => {
          const apply = () => {
            let style = document.getElementById('vjdeck-style');
            if (!style) {
              style = document.createElement('style');
              style.id = 'vjdeck-style';
              document.documentElement.append(style);
            }
            if (style.textContent !== css) style.textContent = css;
            const others = document.adoptedStyleSheets.filter(sheet => sheet !== window.__vjdeckSheet);
            if (style.sheet) {
              if (window.__vjdeckSheet) document.adoptedStyleSheets = others;
              return;
            }
            window.__vjdeckSheet = new CSSStyleSheet();
            window.__vjdeckSheet.replaceSync(css);
            document.adoptedStyleSheets = [...others, window.__vjdeckSheet];
          };
          if (document.documentElement) return apply();
          new MutationObserver((_, observer) => {
            if (!document.documentElement) return;
            observer.disconnect();
            apply();
          }).observe(document, { childList: true });
        })(\(encoded));
        """
    }
}
