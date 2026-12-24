import Foundation

/// The hidden Chromium browser of a web page that effects show (`FXPageModel`).
@MainActor
final class WebBrowserEffectPage: FXPageBrowser {
    private let source: VJDeckCEFSource

    /// Nil when Chromium cannot start.
    init?(_ page: FXWebPage, density: Float, isMuted: Bool, handle: @escaping @MainActor (FXPageEvent) -> Void) {
        guard let source = VJDeckCEFSource(urlString: page.address, script: page.script, width: page.width, height: page.height,
                                           density: density, muted: isMuted) else { return nil }
        self.source = source
        source.onDraw = { surface in MainActor.assumeIsolated { handle(.drew(surface)) } }
        source.onStart = { MainActor.assumeIsolated { handle(.started) } }
        source.onFail = { reason in MainActor.assumeIsolated { handle(.failed(reason)) } }
    }

    func load(_ address: String) { source.loadURLString(address) }
    func reload() { source.reload() }
    func resize(width: Int, height: Int) { source.resize(toWidth: width, height: height) }
    func setDensity(_ density: Float) { source.setDensity(density) }
    func setScript(_ script: String) { source.setScript(script) }
    func setMuted(_ isMuted: Bool) { source.setAudioMuted(isMuted) }
    func setHidden(_ isHidden: Bool) { source.setHidden(isHidden) }
    func draw() { source.draw() }
    func close() { source.close() }
}
