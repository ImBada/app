import Foundation

/// JavaScript injected into each embedded Chromium (CEF) tab.
/// Mirrors the active `<video>` (or `<canvas>`) directly onto a full-bleed WebGL2
/// `<canvas>` inside a hidden same-process OSR popup (`__vjdeck_mirror`).
/// CEF intercepts `__vjdeck_mirror` as a windowless shared-texture browser and
/// delivers native-resolution zero-copy `IOSurfaceRef` frames via `OnAcceleratedPaint`
/// without any webpage UI or ScreenCaptureKit.
///
/// The script itself lives in `WebBrowserVideoTracker.js`, bundled as a resource.
enum WebBrowserVideoTrackerScript {
    static let messageHandlerName = "vjdeckVideoTracker"

    static let source: String = {
        // The bundle that holds this type: the app, or the test bundle that compiles it.
        let bundle = Bundle(for: BundleToken.self)
        guard let url = bundle.url(forResource: "WebBrowserVideoTracker", withExtension: "js"),
              let script = try? String(contentsOf: url, encoding: .utf8) else {
            preconditionFailure("WebBrowserVideoTracker.js is missing from \(bundle.bundlePath)")
        }
        return script
    }()

    private final class BundleToken {}
}
