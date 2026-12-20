import Foundation

/// JavaScript injected into each embedded Chromium (CEF) tab.
/// Shows the active `<video>` (or `<canvas>`) full-bleed inside a hidden same-process OSR
/// popup (`__vjdeck_mirror`): a video as its `captureStream()` track played by a `<video>`
/// there, anything else (or a video that cannot be captured) drawn onto a WebGL2 `<canvas>`.
/// CEF intercepts `__vjdeck_mirror` as a windowless shared-texture browser and
/// delivers native-resolution zero-copy `IOSurfaceRef` frames via `OnAcceleratedPaint`
/// without any webpage UI or ScreenCaptureKit.
///
/// The script lives in `WebBrowser/Resources/VideoTracker/WebBrowserVideoTracker+<Part>.js`,
/// bundled as resources.
/// Each part is a piece of one function body: they share its variables, so they are joined
/// in `parts` order and wrapped in a single function. Function declarations may sit in any
/// part, but a part's top-level statements run in that order, and `Start` runs last.
enum WebBrowserVideoTrackerScript {
    static let messageHandlerName = "vjdeckVideoTracker"

    static let parts = [
        "Core",
        "SiteRules",
        "Output",
        "CORS",
        "Audio",
        "Report",
        "PreviewAtlas",
        "Playback",
        "Focus",
        "Start",
    ]

    static let source: String = {
        // The bundle that holds this type: the app, or the test bundle that compiles it.
        let bundle = Bundle(for: BundleToken.self)
        let body = parts.map { part -> String in
            let name = "WebBrowserVideoTracker+\(part)"
            guard let url = bundle.url(forResource: name, withExtension: "js"),
                  let script = try? String(contentsOf: url, encoding: .utf8) else {
                preconditionFailure("\(name).js is missing from \(bundle.bundlePath)")
            }
            return script
        }
        return "(function() {\n" + body.joined(separator: "\n") + "})();\n"
    }()

    private final class BundleToken {}
}
