import Combine
import Foundation

/// A page that can be bookmarked, with a readable name.
struct WebBrowserBookmarkablePage: Equatable {
    let title: String
    let url: URL
}

/// Engine-agnostic interface bridging a browser tab to its live renderer (CEF Chromium).
@MainActor
protocol WebBrowserPageController: AnyObject {
    func loadURLString(_ urlString: String)
    func goBack()
    func goForward()
    func reload()
    func stopLoading()
    func evaluateJavaScript(_ script: String)
    func setAudioMuted(_ muted: Bool)
    func updateMirrorSize(width: Int, height: Int)
    func close()
}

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

struct WebBrowserDetectedMedia: Equatable {
    let sourceMode: WebBrowserSourceMode
    let sourceWidth: Int
    let sourceHeight: Int
    let isPlaying: Bool
    let isMuted: Bool
    let volume: Double
    let isLooping: Bool
    let playbackRate: Double
    let currentTime: Double
    let duration: Double
    let isLiveStream: Bool
    let isAdPlaying: Bool
    let sourceCount: Int
    let activeIndex: Int
    let isCORSBlocked: Bool

    var resolutionLabel: String? {
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }
        return "\(sourceWidth)×\(sourceHeight)"
    }

    var isSeekable: Bool {
        sourceMode == .video && !isLiveStream && duration > 0
    }

    func withCurrentTime(_ newTime: Double) -> WebBrowserDetectedMedia {
        WebBrowserDetectedMedia(
            sourceMode: sourceMode,
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            isPlaying: isPlaying,
            isMuted: isMuted,
            volume: volume,
            isLooping: isLooping,
            playbackRate: playbackRate,
            currentTime: newTime,
            duration: duration,
            isLiveStream: isLiveStream,
            isAdPlaying: isAdPlaying,
            sourceCount: sourceCount,
            activeIndex: activeIndex,
            isCORSBlocked: isCORSBlocked
        )
    }
}

/// Represents a single browser tab with its own navigation history, media state,
/// Deck-style playback controls, source mode (`Video` / `Canvas`), mute override,
/// and live Chromium (CEF) page controller.
@MainActor
final class WebBrowserTab: Identifiable, ObservableObject {
    static let minPlaybackRate: Double = 0.25
    static let maxPlaybackRate: Double = 2.0
    static let defaultPlaybackRate: Double = 1.0

    /// Piecewise-linear mapping that places `1.00×` dead-center (`0.5`) on the fader:
    /// `[0.0, 0.5] -> [0.25×, 1.00×]`, `[0.5, 1.0] -> [1.00×, 2.00×]`.
    static func rate(forNormalizedFader position: Double) -> Double {
        let p = max(0, min(1, position))
        if p <= 0.5 {
            return minPlaybackRate + (p / 0.5) * (defaultPlaybackRate - minPlaybackRate)
        } else {
            return defaultPlaybackRate + ((p - 0.5) / 0.5) * (maxPlaybackRate - defaultPlaybackRate)
        }
    }

    static func normalizedFader(forRate rate: Double) -> Double {
        let r = max(minPlaybackRate, min(maxPlaybackRate, rate))
        if r <= defaultPlaybackRate {
            return 0.5 * (r - minPlaybackRate) / (defaultPlaybackRate - minPlaybackRate)
        } else {
            return 0.5 + 0.5 * (r - defaultPlaybackRate) / (maxPlaybackRate - defaultPlaybackRate)
        }
    }

    let id: UUID
    @Published var urlText: String
    @Published var currentURL: URL?
    @Published var title: String
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var estimatedProgress: Double = 0
    @Published var navigationError: String?
    @Published var detectedMedia: WebBrowserDetectedMedia?
    @Published var isPageMuted = false
    @Published var volume: Double = 1.0
    @Published var isLooping = true
    @Published var playbackRate: Double = 1.0
    @Published private(set) var activeNudgeRate: Double?
    @Published var cuePointSeconds: Double = 0
    @Published var isCueHeld = false
    @Published var sourceMode: WebBrowserSourceMode = .video

    private var isCuePreviewing = false
    private var lastNonZeroVolume: Double = 1.0
    private var lastSeekTargetTime: Double?
    private var lastSeekUptimeNs: UInt64 = 0
    private var lastRateEditUptimeNs: UInt64 = 0
    private var lastVolumeEditUptimeNs: UInt64 = 0
    private var lastCaptureGeometry: (width: Int, height: Int, hasSource: Bool, corsBlocked: Bool)?

    private static let localEditGraceNs: UInt64 = 350_000_000

    weak var pageController: (any WebBrowserPageController)?

    var hasVideo: Bool {
        detectedMedia?.sourceMode == .video
    }

    /// The live rate currently applied to the video (temporary hold nudge if active, otherwise sustained fader rate).
    var effectivePlaybackRate: Double {
        activeNudgeRate ?? playbackRate
    }

    var isSpeedNudging: Bool {
        activeNudgeRate != nil
    }

    init(
        id: UUID = UUID(),
        initialURLString: String = WebBrowserURLResolver.defaultHomeURL.absoluteString,
        title: String = "New Tab"
    ) {
        self.id = id
        self.urlText = initialURLString
        self.title = title
    }

    func shouldNotifyCaptureService(width: Int, height: Int, hasSource: Bool, corsBlocked: Bool) -> Bool {
        let next = (width: width, height: height, hasSource: hasSource, corsBlocked: corsBlocked)
        if let prev = lastCaptureGeometry,
           prev.width == next.width,
           prev.height == next.height,
           prev.hasSource == next.hasSource,
           prev.corsBlocked == next.corsBlocked {
            return false
        }
        lastCaptureGeometry = next
        return true
    }

    func resetCaptureGeometryCache() {
        lastCaptureGeometry = nil
    }

    func load(url: URL) {
        navigationError = nil
        urlText = url.absoluteString
        pageController?.loadURLString(url.absoluteString)
    }

    func goBack() { pageController?.goBack() }
    func goForward() { pageController?.goForward() }

    func reloadOrStop() {
        guard let pageController else { return }
        if isLoading {
            pageController.stopLoading()
        } else if currentURL != nil {
            navigationError = nil
            pageController.reload()
        } else if let url = WebBrowserURLResolver.resolve(urlText) {
            load(url: url)
        }
    }

    func togglePlayPause() {
        if isCueHeld {
            isCueHeld = false
            if isCuePreviewing {
                // CUE + Play during a held preview commits playback: releasing CUE no longer snaps
                // back (standard DJ deck behavior).
                isCuePreviewing = false
                return
            }
            // CUE was pressed while playing (now paused at the cue point): Play resumes playback.
        }
        pageController?.evaluateJavaScript("window.__vjdeckTogglePlayPause && window.__vjdeckTogglePlayPause();")
    }

    func seek(to seconds: Double) {
        guard let media = detectedMedia, media.isSeekable else { return }
        let clamped = max(0, min(media.duration, seconds))
        lastSeekTargetTime = clamped
        lastSeekUptimeNs = DispatchTime.now().uptimeNanoseconds
        detectedMedia = media.withCurrentTime(clamped)
        pageController?.evaluateJavaScript("window.__vjdeckSeek && window.__vjdeckSeek(\(clamped));")
    }

    func seek(toNormalized normalized: Double) {
        guard let media = detectedMedia, media.isSeekable else { return }
        let clamped = max(0, min(1, normalized))
        seek(to: clamped * media.duration)
    }

    func seekBy(_ deltaSeconds: Double) {
        guard let media = detectedMedia, media.isSeekable else { return }
        let target = max(0, min(media.duration, media.currentTime + deltaSeconds))
        seek(to: target)
    }

    func toggleLoop() {
        setLoop(!isLooping)
    }

    func setLoop(_ enabled: Bool) {
        isLooping = enabled
        let jsBool = enabled ? "true" : "false"
        pageController?.evaluateJavaScript("window.__vjdeckSetLoop && window.__vjdeckSetLoop(\(jsBool));")
    }

    func applyLoopOverrideIfNeeded() {
        let jsBool = isLooping ? "true" : "false"
        pageController?.evaluateJavaScript("window.__vjdeckSetLoop && window.__vjdeckSetLoop(\(jsBool));")
    }

    func setMuted(_ muted: Bool) {
        isPageMuted = muted
        pageController?.setAudioMuted(muted)
        let jsBool = muted ? "true" : "false"
        pageController?.evaluateJavaScript("window.__vjdeckSetMuted && window.__vjdeckSetMuted(\(jsBool));")
    }

    /// Toggles mute intelligently: if unmuting from 0% volume, restores the last non-zero volume.
    func toggleMute() {
        if isPageMuted || volume <= 0.001 {
            if volume <= 0.001 {
                let restored = max(0.05, min(1.0, lastNonZeroVolume))
                setVolume(restored)
            } else {
                setMuted(false)
            }
        } else {
            setMuted(true)
        }
    }

    func setVolume(_ value: Double) {
        let clamped = max(0, min(1, value))
        if clamped > 0.01 {
            lastNonZeroVolume = clamped
        }
        let willUnmute = clamped > 0.001 && isPageMuted
        guard abs(clamped - volume) >= 0.004 || willUnmute else { return }
        volume = clamped
        if willUnmute {
            isPageMuted = false
            pageController?.setAudioMuted(false)
        }
        lastVolumeEditUptimeNs = DispatchTime.now().uptimeNanoseconds
        pageController?.evaluateJavaScript("window.__vjdeckSetVolume && window.__vjdeckSetVolume(\(clamped));")
    }

    func applyMuteOverrideIfNeeded() {
        pageController?.setAudioMuted(isPageMuted)
        guard isPageMuted else { return }
        pageController?.evaluateJavaScript("window.__vjdeckSetMuted && window.__vjdeckSetMuted(true);")
    }

    func applySourceMode() {
        let modeStr = sourceMode.rawValue
        pageController?.evaluateJavaScript("window.__vjdeckSetSourceMode && window.__vjdeckSetSourceMode('\(modeStr)');")
    }

    func setPlaybackRate(_ rate: Double) {
        let clamped = max(Self.minPlaybackRate, min(Self.maxPlaybackRate, rate))
        guard abs(clamped - playbackRate) >= 0.001 else { return }
        playbackRate = clamped
        lastRateEditUptimeNs = DispatchTime.now().uptimeNanoseconds
        guard activeNudgeRate == nil else { return }
        applyPlaybackRateToWebView(clamped)
    }

    func resetPlaybackRate() {
        setPlaybackRate(Self.defaultPlaybackRate)
    }

    /// Temporarily overrides `<video>.playbackRate` while a fixed-speed Slow/Fast
    /// button is held down, matching VJDeck's Deck nudge behavior.
    func beginSpeedNudge(_ rate: Double) {
        let clamped = max(Self.minPlaybackRate, min(Self.maxPlaybackRate, rate))
        activeNudgeRate = clamped
        applyPlaybackRateToWebView(clamped)
    }

    /// Releases the momentary speed nudge and immediately restores the sustained `playbackRate`.
    func endSpeedNudge() {
        guard activeNudgeRate != nil else { return }
        activeNudgeRate = nil
        lastRateEditUptimeNs = DispatchTime.now().uptimeNanoseconds
        applyPlaybackRateToWebView(playbackRate)
    }

    func clearActiveSpeedNudge() {
        activeNudgeRate = nil
    }

    func resetCueState() {
        cuePointSeconds = 0
        isCueHeld = false
        isCuePreviewing = false
        lastSeekTargetTime = nil
        lastSeekUptimeNs = 0
    }

    func shouldAcceptTelemetryRate(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        guard !isSpeedNudging else { return false }
        return nowNs < lastRateEditUptimeNs || (nowNs - lastRateEditUptimeNs) >= Self.localEditGraceNs
    }

    func shouldAcceptTelemetryVolume(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        nowNs < lastVolumeEditUptimeNs || (nowNs - lastVolumeEditUptimeNs) >= Self.localEditGraceNs
    }

    func resolvedTelemetryCurrentTime(_ reportedTime: Double, nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Double {
        guard let target = lastSeekTargetTime else { return reportedTime }
        if nowNs >= lastSeekUptimeNs && (nowNs - lastSeekUptimeNs) < Self.localEditGraceNs {
            if abs(reportedTime - target) <= 1.2 {
                lastSeekTargetTime = nil
                return reportedTime
            }
            return target
        }
        lastSeekTargetTime = nil
        return reportedTime
    }

    func syncVolumeFromTelemetry(_ reportedVolume: Double) {
        let clamped = max(0, min(1, reportedVolume))
        if clamped > 0.01 {
            lastNonZeroVolume = clamped
        }
        if abs(volume - clamped) > 0.01 {
            volume = clamped
        }
    }

    private func applyPlaybackRateToWebView(_ rate: Double) {
        pageController?.evaluateJavaScript("window.__vjdeckSetPlaybackRate && window.__vjdeckSetPlaybackRate(\(rate));")
    }

    func setCuePointHere() {
        guard let media = detectedMedia, media.isSeekable else { return }
        cuePointSeconds = max(0, min(media.duration, media.currentTime))
    }

    func setCuePoint(atNormalized normalized: Double) {
        guard let media = detectedMedia, media.isSeekable else { return }
        let clamped = max(0, min(1, normalized))
        cuePointSeconds = clamped * media.duration
    }

    /// DJ-style CUE press:
    /// - While playing: jumps back to `cuePointSeconds` and pauses.
    /// - While paused: updates cue point if moved away, then plays while held.
    func cuePress() {
        guard let media = detectedMedia, media.isSeekable else { return }
        isCueHeld = true
        let clampedCue = max(0, min(media.duration, cuePointSeconds))
        if media.isPlaying {
            isCuePreviewing = false
            cuePointSeconds = clampedCue
            pageController?.evaluateJavaScript("window.__vjdeckCueStop && window.__vjdeckCueStop(\(clampedCue));")
        } else {
            // If paused at a different position, save it as the new cue point (DJ CDJ behavior).
            if abs(media.currentTime - clampedCue) > 0.15 {
                cuePointSeconds = max(0, min(media.duration, media.currentTime))
            }
            isCuePreviewing = true
            let cue = cuePointSeconds
            pageController?.evaluateJavaScript("window.__vjdeckCuePreview && window.__vjdeckCuePreview(\(cue));")
        }
    }

    func cueRelease() {
        guard isCueHeld else { return }
        isCueHeld = false
        if isCuePreviewing {
            isCuePreviewing = false
            let cue = cuePointSeconds
            pageController?.evaluateJavaScript("window.__vjdeckCueStop && window.__vjdeckCueStop(\(cue));")
        }
    }

    func cycleDetectedSource() {
        pageController?.evaluateJavaScript("window.__vjdeckSelectNextSource && window.__vjdeckSelectNextSource();")
    }

    func pauseAllMedia() {
        activeNudgeRate = nil
        pageController?.evaluateJavaScript("window.__vjdeckPauseAll && window.__vjdeckPauseAll();")
    }

    func requestMirrorRefresh() {
        applySourceMode()
        pageController?.evaluateJavaScript("window.__vjdeckForceReport && window.__vjdeckForceReport();")
    }
}

/// JavaScript injected into each embedded Chromium (CEF) tab.
/// Mirrors the active `<video>` (or `<canvas>`) directly onto a full-bleed WebGL2
/// `<canvas>` inside a hidden same-process OSR popup (`__vjdeck_mirror`).
/// CEF intercepts `__vjdeck_mirror` as a windowless shared-texture browser and
/// delivers native-resolution zero-copy `IOSurfaceRef` frames via `OnAcceleratedPaint`
/// without any webpage UI or ScreenCaptureKit.
enum WebBrowserVideoTrackerScript {
    static let messageHandlerName = "vjdeckVideoTracker"

    static let source: String = #"""
    (function() {
      if (window.__vjdeckMirrorInstalled) return;
      window.__vjdeckMirrorInstalled = true;

      const MIRROR_ID = '__vjdeck_gpu_mirror';
      const MAX_W = 3840;
      const MAX_H = 2160;

      let sourceMode = 'video'; // 'video' | 'canvas'
      let pinnedElement = null;
      let canvasTarget = null; // canvas the per-frame loop blits; re-picked by report()
      let activeVideo = null;
      let activeVideoCallbackId = null;
      let rafId = null;
      let forceMuteState = null;
      let loopOverride = true;
      let lastSignature = '';
      let lastCORSBlocked = false;

      let mirrorWin = null;
      let mirrorCanvas = null;
      let gl = null;
      let program = null;
      let texture = null;

      function resetMirrorGL() {
        if (mirrorCanvas && mirrorCanvas.parentNode) {
          try { mirrorCanvas.parentNode.removeChild(mirrorCanvas); } catch (_) {}
        }
        mirrorCanvas = null;
        gl = null;
        program = null;
        texture = null;
      }

      function closeMirrorWindow() {
        resetMirrorGL();
        if (mirrorWin && !mirrorWin.closed) {
          try { mirrorWin.close(); } catch (_) {}
        }
        mirrorWin = null;
      }

      window.addEventListener('pagehide', closeMirrorWindow);
      window.addEventListener('beforeunload', closeMirrorWindow);

      function ensureMirrorGL() {
        if (gl && gl.isContextLost && gl.isContextLost()) {
          resetMirrorGL();
        }
        if (mirrorWin && mirrorWin.closed) {
          mirrorWin = null;
          resetMirrorGL();
        }
        if (!mirrorWin) {
          try {
            mirrorWin = window.open('about:blank', '__vjdeck_mirror');
          } catch (_) {
            mirrorWin = null;
          }
          if (!mirrorWin || !mirrorWin.document) {
            mirrorWin = null;
            return false;
          }
          try {
            const mdoc = mirrorWin.document;
            mdoc.documentElement.style.cssText = 'margin:0;padding:0;width:100%;height:100%;overflow:hidden;background:#000;';
            mdoc.body.style.cssText = 'margin:0;padding:0;width:100%;height:100%;overflow:hidden;background:#000;';
          } catch (_) {}
        }
        if (!mirrorCanvas) {
          const mdoc = mirrorWin.document;
          mirrorCanvas = mdoc.createElement('canvas');
          mirrorCanvas.id = MIRROR_ID;
          mirrorCanvas.width = 2;
          mirrorCanvas.height = 2;
          mirrorCanvas.style.cssText = 'position:fixed;inset:0;width:100vw;height:100vh;display:block;';
          mirrorCanvas.addEventListener('webglcontextlost', (e) => {
            e.preventDefault();
            gl = null;
            program = null;
            texture = null;
          }, false);
          mdoc.body.appendChild(mirrorCanvas);
        }
        if (gl) return true;

        gl = mirrorCanvas.getContext('webgl2', {
          alpha: false,
          antialias: false,
          depth: false,
          stencil: false,
          preserveDrawingBuffer: false,
          powerPreference: 'high-performance'
        });
        if (!gl) return false;

        const vs = gl.createShader(gl.VERTEX_SHADER);
        gl.shaderSource(vs, `#version 300 es
          out vec2 uv;
          void main() {
            vec2 p = vec2((gl_VertexID & 1) * 2 - 1, (gl_VertexID >> 1) * 2 - 1);
            uv = vec2(p.x * 0.5 + 0.5, 1.0 - (p.y * 0.5 + 0.5));
            gl_Position = vec4(p, 0.0, 1.0);
          }`);
        gl.compileShader(vs);

        const fs = gl.createShader(gl.FRAGMENT_SHADER);
        gl.shaderSource(fs, `#version 300 es
          precision mediump float;
          uniform sampler2D uTex;
          in vec2 uv;
          out vec4 col;
          void main() {
            col = texture(uTex, uv);
          }`);
        gl.compileShader(fs);

        program = gl.createProgram();
        gl.attachShader(program, vs);
        gl.attachShader(program, fs);
        gl.linkProgram(program);

        texture = gl.createTexture();
        gl.bindTexture(gl.TEXTURE_2D, texture);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
        return true;
      }

      function collectElements(root, tagName, out) {
        if (!root) return;
        let nodes;
        try {
          nodes = root.querySelectorAll(tagName + ', iframe');
        } catch (_) {
          return;
        }
        for (const el of nodes) {
          if (el.tagName === tagName) {
            if (el.id !== MIRROR_ID) out.push(el);
          } else if (el.tagName === 'IFRAME') {
            try {
              if (el.contentDocument) collectElements(el.contentDocument, tagName, out);
            } catch (_) {}
          }
        }
        let all;
        try {
          all = root.querySelectorAll('*');
        } catch (_) {
          return;
        }
        for (const el of all) {
          if (el.shadowRoot) collectElements(el.shadowRoot, tagName, out);
        }
      }

      // Walking the whole DOM (and every shadow root) is expensive on heavy pages, so element lists are
      // cached. They refresh after light-DOM changes (at most every 400 ms), every 1.5 s regardless
      // (shadow-root changes are not observed), or as soon as a cached element is detached.
      const CANDIDATE_REFRESH_MIN_MS = 400;
      const CANDIDATE_REFRESH_MAX_MS = 1500;
      const candidateCache = {};
      let domGeneration = 0;
      try {
        new MutationObserver(() => { domGeneration++; })
          .observe(document, { childList: true, subtree: true });
      } catch (_) {}

      function invalidateCandidateCache() {
        for (const key of Object.keys(candidateCache)) delete candidateCache[key];
      }

      function collectCached(tagName) {
        const now = performance.now();
        const cached = candidateCache[tagName];
        if (cached) {
          const age = now - cached.time;
          const stale = age >= CANDIDATE_REFRESH_MAX_MS
            || (cached.generation !== domGeneration && age >= CANDIDATE_REFRESH_MIN_MS)
            || cached.elements.some(el => !el.isConnected);
          if (!stale) return cached.elements;
        }
        const elements = [];
        collectElements(document, tagName, elements);
        candidateCache[tagName] = { elements, time: now, generation: domGeneration };
        return elements;
      }

      function getVideoCandidates() {
        const raw = collectCached('VIDEO');
        const candidates = [];
        for (const v of raw) {
          const vw = v.videoWidth || 0;
          const vh = v.videoHeight || 0;
          if (vw < 16 || vh < 16 || v.readyState < 2) continue;
          const rect = v.getBoundingClientRect();
          const playing = !v.paused && !v.ended;
          const pixels = vw * vh;
          const layoutArea = Math.max(0, rect.width) * Math.max(0, rect.height);
          candidates.push({ el: v, width: vw, height: vh, playing, pixels, layoutArea });
        }
        candidates.sort((a, b) => {
          if (a.playing !== b.playing) return a.playing ? -1 : 1;
          if (a.layoutArea !== b.layoutArea) return b.layoutArea - a.layoutArea;
          return b.pixels - a.pixels;
        });
        return candidates;
      }

      function getCanvasCandidates() {
        const raw = collectCached('CANVAS');
        const candidates = [];
        for (const c of raw) {
          const cw = c.width || 0;
          const ch = c.height || 0;
          if (cw < 64 || ch < 64) continue;
          const rect = c.getBoundingClientRect();
          if (rect.width < 32 || rect.height < 32) continue;
          candidates.push({
            el: c,
            width: cw,
            height: ch,
            playing: true,
            pixels: cw * ch,
            layoutArea: rect.width * rect.height
          });
        }
        candidates.sort((a, b) => b.layoutArea - a.layoutArea || b.pixels - a.pixels);
        return candidates;
      }

      function pickCandidate() {
        const list = sourceMode === 'canvas' ? getCanvasCandidates() : getVideoCandidates();
        if (!list.length) {
          pinnedElement = null;
          return { candidate: null, count: 0, index: 0 };
        }
        if (pinnedElement) {
          const idx = list.findIndex(c => c.el === pinnedElement);
          if (idx >= 0) return { candidate: list[idx], count: list.length, index: idx };
          pinnedElement = null;
        }
        return { candidate: list[0], count: list.length, index: 0 };
      }

      function clampedDimensions(w, h) {
        let outW = Math.min(MAX_W, Math.max(2, w | 0));
        let outH = Math.min(MAX_H, Math.max(2, h | 0));
        if (w > MAX_W || h > MAX_H) {
          const scale = Math.min(MAX_W / w, MAX_H / h);
          outW = Math.max(2, Math.round(w * scale));
          outH = Math.max(2, Math.round(h * scale));
        }
        return [outW, outH];
      }

      function blitElement(el, srcW, srcH) {
        if (!ensureMirrorGL()) return false;
        const [targetW, targetH] = clampedDimensions(srcW, srcH);
        const resized = mirrorCanvas.width !== targetW || mirrorCanvas.height !== targetH;
        if (resized) {
          mirrorCanvas.width = targetW;
          mirrorCanvas.height = targetH;
        }
        try {
          const drawW = gl.drawingBufferWidth || targetW;
          const drawH = gl.drawingBufferHeight || targetH;
          gl.viewport(0, 0, drawW, drawH);
          gl.useProgram(program);
          gl.bindTexture(gl.TEXTURE_2D, texture);
          gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, el);
          gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
          if (lastCORSBlocked || resized) {
            lastCORSBlocked = false;
            report(true);
          }
          return true;
        } catch (err) {
          const isSecurity = err && (err.name === 'SecurityError' || String(err).includes('SecurityError'));
          if (isSecurity && !lastCORSBlocked) {
            lastCORSBlocked = true;
            report(true);
          }
          return false;
        }
      }

      function detachVideoCallback() {
        if (activeVideo && activeVideoCallbackId !== null && activeVideo.cancelVideoFrameCallback) {
          try { activeVideo.cancelVideoFrameCallback(activeVideoCallbackId); } catch (_) {}
        }
        activeVideo = null;
        activeVideoCallbackId = null;
      }

      function attachVideoCallback(v) {
        if (activeVideo === v) return;
        detachVideoCallback();
        activeVideo = v;
        lastCORSBlocked = false;

        if (v.readyState >= 2 && v.videoWidth > 0 && v.videoHeight > 0) {
          blitElement(v, v.videoWidth, v.videoHeight);
        }

        if (v.requestVideoFrameCallback) {
          const onFrame = () => {
            if (activeVideo !== v || sourceMode !== 'video') return;
            if (v.readyState >= 2 && v.videoWidth > 0 && v.videoHeight > 0) {
              blitElement(v, v.videoWidth, v.videoHeight);
            }
            activeVideoCallbackId = v.requestVideoFrameCallback(onFrame);
          };
          activeVideoCallbackId = v.requestVideoFrameCallback(onFrame);
        }
      }

      function ensureCanvasLoop() {
        if (rafId !== null) return;
        const step = () => {
          rafId = null;
          if (sourceMode === 'canvas') {
            // Per-frame blits reuse report()'s pick instead of re-walking the DOM every frame.
            if (!canvasTarget || !canvasTarget.isConnected) {
              const picked = pickCandidate();
              canvasTarget = picked.candidate ? picked.candidate.el : null;
            }
            if (canvasTarget && canvasTarget.width > 0 && canvasTarget.height > 0) {
              blitElement(canvasTarget, canvasTarget.width, canvasTarget.height);
            }
            rafId = window.requestAnimationFrame(step);
          } else if (activeVideo && !activeVideo.requestVideoFrameCallback) {
            if (activeVideo.readyState >= 2 && activeVideo.videoWidth > 0 && activeVideo.videoHeight > 0) {
              blitElement(activeVideo, activeVideo.videoWidth, activeVideo.videoHeight);
            }
            rafId = window.requestAnimationFrame(step);
          }
        };
        rafId = window.requestAnimationFrame(step);
      }

      function isAdPlaying(v) {
        try {
          const doc = (v && v.ownerDocument) || document;
          const overlaySelector =
            '.ytp-ad-player-overlay, .ytp-ad-player-overlay-layout, .ytp-ad-skip-button-modern, .ytp-skip-ad-button';
          if (v && v.closest) {
            const ytPlayer = v.closest('.html5-video-player, #movie_player');
            if (ytPlayer) {
              if (ytPlayer.classList.contains('ad-showing') || ytPlayer.classList.contains('ad-interrupting')) {
                return true;
              }
              const scopedOverlay = ytPlayer.querySelector(overlaySelector);
              return !!(scopedOverlay && (scopedOverlay.offsetWidth > 0 || scopedOverlay.offsetHeight > 0));
            }
            if (v.closest('.ima-ad-container, .video-ads, [data-ad-playing="true"]')) {
              return true;
            }
          }
          if (doc.querySelector('.html5-video-player.ad-showing, .html5-video-player.ad-interrupting')) {
            return true;
          }
          const adOverlay = doc.querySelector(overlaySelector);
          if (adOverlay && (adOverlay.offsetWidth > 0 || adOverlay.offsetHeight > 0)) {
            return true;
          }
        } catch (_) {}
        return false;
      }

      function syncVideoLoop(v, knownAdPlaying) {
        if (!v) return;
        const adPlaying = (typeof knownAdPlaying === 'boolean') ? knownAdPlaying : isAdPlaying(v);
        const shouldLoop = !!(loopOverride && !adPlaying);
        if (shouldLoop && !v.loop) {
          try { v.loop = true; } catch (_) {}
        } else if (!shouldLoop && v.loop) {
          try { v.loop = false; } catch (_) {}
        }
      }

      function report(force) {
        const picked = pickCandidate();
        let payload;
        canvasTarget = (picked.candidate && sourceMode === 'canvas') ? picked.candidate.el : null;
        if (!picked.candidate) {
          detachVideoCallback();
          lastCORSBlocked = false;
          payload = { found: false, mode: sourceMode, count: 0, corsBlocked: false };
        } else {
          const c = picked.candidate;
          const [targetW, targetH] = clampedDimensions(c.width, c.height);
          if (sourceMode === 'video') {
            const v = c.el;
            if (forceMuteState === true && !v.muted) {
              try { v.muted = true; } catch (_) {}
            }
            const adPlaying = isAdPlaying(v);
            syncVideoLoop(v, adPlaying);
            attachVideoCallback(v);
            if (!v.requestVideoFrameCallback) ensureCanvasLoop();
            const reportedW = (gl && gl.drawingBufferWidth > 2) ? gl.drawingBufferWidth : targetW;
            const reportedH = (gl && gl.drawingBufferHeight > 2) ? gl.drawingBufferHeight : targetH;
            const dur = Number.isFinite(v.duration) && v.duration > 0 ? v.duration : 0;
            const isLive = !Number.isFinite(v.duration) || v.duration <= 0 || v.duration > 86400 * 7;
            const cur = Number.isFinite(v.currentTime) && v.currentTime >= 0 ? Math.round(v.currentTime * 10) / 10 : 0;
            payload = {
              found: true,
              mode: 'video',
              sourceWidth: reportedW,
              sourceHeight: reportedH,
              isPlaying: c.playing,
              isMuted: !!v.muted || v.volume === 0,
              volume: typeof v.volume === 'number' ? Math.round(v.volume * 100) / 100 : 1.0,
              isLooping: !!loopOverride,
              playbackRate: Number(v.playbackRate) || 1.0,
              currentTime: cur,
              duration: isLive ? 0 : Math.round(dur * 10) / 10,
              isLive: isLive,
              isAdPlaying: adPlaying,
              count: picked.count,
              activeIndex: picked.index,
              corsBlocked: lastCORSBlocked
            };
          } else {
            detachVideoCallback();
            ensureCanvasLoop();
            const reportedW = (gl && gl.drawingBufferWidth > 2) ? gl.drawingBufferWidth : targetW;
            const reportedH = (gl && gl.drawingBufferHeight > 2) ? gl.drawingBufferHeight : targetH;
            payload = {
              found: true,
              mode: 'canvas',
              sourceWidth: reportedW,
              sourceHeight: reportedH,
              isPlaying: true,
              isMuted: false,
              volume: 1.0,
              isLooping: false,
              playbackRate: 1.0,
              currentTime: 0,
              duration: 0,
              isLive: true,
              isAdPlaying: false,
              count: picked.count,
              activeIndex: picked.index,
              corsBlocked: lastCORSBlocked
            };
          }
        }

        const sig = JSON.stringify(payload);
        if (!force && sig === lastSignature) return;
        lastSignature = sig;
        try {
          console.debug('__VJDECK_MSG__:' + sig);
        } catch (_) {}
      }

      window.__vjdeckSetSourceMode = function(mode) {
        const next = (mode === 'canvas') ? 'canvas' : 'video';
        if (sourceMode !== next) {
          sourceMode = next;
          pinnedElement = null;
          lastCORSBlocked = false;
          detachVideoCallback();
        }
        report(true);
      };

      window.__vjdeckForceReport = function() {
        invalidateCandidateCache();
        const picked = pickCandidate();
        if (picked.candidate) {
          blitElement(picked.candidate.el, picked.candidate.width, picked.candidate.height);
        }
        report(true);
      };

      window.__vjdeckSelectNextSource = function() {
        const list = sourceMode === 'canvas' ? getCanvasCandidates() : getVideoCandidates();
        if (list.length <= 1) return;
        const picked = pickCandidate();
        const nextIdx = (picked.index + 1) % list.length;
        pinnedElement = list[nextIdx].el;
        lastCORSBlocked = false;
        report(true);
      };

      function activeTargetVideo() {
        const list = getVideoCandidates();
        if (!list.length) return null;
        if (pinnedElement && pinnedElement.tagName === 'VIDEO') {
          const match = list.find(c => c.el === pinnedElement);
          if (match) return match.el;
        }
        return list[0].el;
      }

      window.__vjdeckTogglePlayPause = function() {
        const v = activeTargetVideo();
        if (!v) return;
        if (v.paused) {
          const p = v.play();
          if (p && p.catch) p.catch(() => {});
        } else {
          v.pause();
        }
        setTimeout(() => report(true), 60);
      };

      window.__vjdeckSeek = function(seconds) {
        const v = activeTargetVideo();
        if (!v || !Number.isFinite(v.duration) || v.duration <= 0) return;
        const target = Math.max(0, Math.min(v.duration, Number(seconds) || 0));
        try { v.currentTime = target; } catch (_) {}
        report(true);
      };

      window.__vjdeckSetLoop = function(enabled) {
        loopOverride = !!enabled;
        syncVideoLoop(activeTargetVideo());
        report(true);
      };

      window.__vjdeckCuePreview = function(cueSeconds) {
        const v = activeTargetVideo();
        if (!v) return;
        if (Number.isFinite(v.duration) && v.duration > 0) {
          const target = Math.max(0, Math.min(v.duration, Number(cueSeconds) || 0));
          if (Math.abs(v.currentTime - target) > 0.05) {
            try { v.currentTime = target; } catch (_) {}
          }
        }
        const p = v.play();
        if (p && p.catch) p.catch(() => {});
        setTimeout(() => report(true), 40);
      };

      window.__vjdeckCueStop = function(cueSeconds) {
        const v = activeTargetVideo();
        if (!v) return;
        try { v.pause(); } catch (_) {}
        if (Number.isFinite(v.duration) && v.duration > 0) {
          const target = Math.max(0, Math.min(v.duration, Number(cueSeconds) || 0));
          try { v.currentTime = target; } catch (_) {}
        }
        setTimeout(() => {
          if (v.readyState >= 2 && v.videoWidth > 0 && v.videoHeight > 0) {
            blitElement(v, v.videoWidth, v.videoHeight);
          }
          report(true);
        }, 40);
      };

      window.__vjdeckSetVolume = function(vol) {
        const clamped = Math.max(0, Math.min(1, Number(vol)));
        if (!Number.isFinite(clamped)) return;
        if (clamped > 0.001) {
          forceMuteState = null;
        }
        const videos = [];
        collectElements(document, 'VIDEO', videos);
        for (const v of videos) {
          try {
            v.volume = clamped;
            if (clamped > 0.001 && v.muted) v.muted = false;
          } catch (_) {}
        }
        try {
          document.querySelectorAll('audio').forEach(a => {
            a.volume = clamped;
            if (clamped > 0.001 && a.muted) a.muted = false;
          });
        } catch (_) {}
        report(true);
      };

      window.__vjdeckSetMuted = function(muted) {
        const shouldMute = !!muted;
        forceMuteState = shouldMute ? true : null;
        const videos = [];
        collectElements(document, 'VIDEO', videos);
        for (const v of videos) {
          try { v.muted = shouldMute; } catch (_) {}
        }
        try {
          document.querySelectorAll('audio').forEach(a => { a.muted = shouldMute; });
        } catch (_) {}
        report(true);
      };

      window.__vjdeckSetPlaybackRate = function(rate) {
        const v = activeTargetVideo();
        if (!v) return;
        const r = Math.max(0.25, Math.min(2.0, Number(rate) || 1.0));
        try { v.playbackRate = r; } catch (_) {}
        report(true);
      };

      window.__vjdeckPauseAll = function() {
        const videos = [];
        collectElements(document, 'VIDEO', videos);
        for (const v of videos) {
          try { v.pause(); } catch (_) {}
        }
        try {
          document.querySelectorAll('audio').forEach(a => { a.pause(); });
        } catch (_) {}
        report(true);
      };

      ['play', 'pause', 'playing', 'ended', 'loadedmetadata', 'loadeddata', 'canplay', 'seeked', 'resize', 'ratechange', 'volumechange'].forEach(evt => {
        document.addEventListener(evt, (e) => {
          if (sourceMode === 'video' && e.target && e.target.tagName === 'VIDEO') {
            const v = e.target;
            if (v === activeVideo) {
              syncVideoLoop(v);
            }
            if (evt === 'ended' && loopOverride && v === activeVideo && !isAdPlaying(v)) {
              try {
                v.currentTime = 0;
                const p = v.play();
                if (p && p.catch) p.catch(() => {});
              } catch (_) {}
            }
            if (v === activeVideo && v.readyState >= 2 && v.videoWidth > 0 && v.videoHeight > 0) {
              blitElement(v, v.videoWidth, v.videoHeight);
            }
          }
          report(false);
        }, true);
      });

      setInterval(() => report(false), 180);
      report(true);
    })();
    """#
}

/// Manages multiple tabs in the Web Browser window, per-tab Chromium navigation,
/// and independent per-tab Deck 1~4 GPU routing (switching tabs never breaks or
/// reassigns any Deck until the user manually clicks that Deck from another tab).
@MainActor
final class WebBrowserViewModel: ObservableObject {
    private static let lastURLKey = "webBrowserLastURL"
    private static let showBookmarksKey = "webBrowserShowBookmarks"

    @Published private(set) var tabs: [WebBrowserTab]
    @Published var selectedTabID: UUID

    /// Right sidebar with the bookmark list.
    @Published var showBookmarksSidebar = UserDefaults.standard.bool(forKey: showBookmarksKey) {
        didSet { UserDefaults.standard.set(showBookmarksSidebar, forKey: Self.showBookmarksKey) }
    }
    /// Debug-only GPU texture preview sidebar (Debug builds; right-click the GPU status chip).
    @Published var showMiniPreview = false
    @Published var addressBarFocusTrigger: Int = 0
    /// Shortcuts a focused web page left unhandled, for the window to perform.
    let commands = PassthroughSubject<WebBrowserCommand, Never>()
    @Published private(set) var availableDeckNumbers: [Int] = []
    /// Maps each routed Deck number (1...4) to the specific Browser tab ID it is bound to.
    @Published private(set) var deckTabAssignments: [Int: UUID] = [:]

    var isEditingAddressBar = false
    let captureService: WebBrowserCaptureService

    private var cancellables = Set<AnyCancellable>()
    private var deckBrowserObservers: [Int: AnyCancellable] = [:]
    private var selectedTabObserver: AnyCancellable?

    var selectedTab: WebBrowserTab {
        tabs.first(where: { $0.id == selectedTabID }) ?? tabs[0]
    }

    /// All tab IDs currently routed to at least one Deck (1...4).
    var routedTabIDs: Set<UUID> {
        Set(deckTabAssignments.values)
    }

    /// All deck numbers currently bound to any tab.
    var routedDeckNumbers: Set<Int> {
        Set(deckTabAssignments.keys)
    }

    /// Sorted deck numbers currently bound to a specific tab.
    func deckNumbers(for tabID: UUID) -> [Int] {
        deckTabAssignments.compactMap { $0.value == tabID ? $0.key : nil }.sorted()
    }

    /// Title of the tab currently assigned to `deckNumber`, if any.
    func assignedTabTitle(for deckNumber: Int) -> String? {
        guard let tabID = deckTabAssignments[deckNumber] else { return nil }
        return tabs.first(where: { $0.id == tabID })?.title
    }

    /// All tab IDs that must remain compositing (`isHidden = false`) so their GPU
    /// `IOSurface`s keep pumping 60fps frames even when covered by another tab.
    var liveCompositingTabIDs: Set<UUID> {
        var ids = routedTabIDs
        ids.insert(selectedTabID)
        return ids
    }

    // Convenience accessors forwarding the selected tab for top-bar UI bindings
    var urlText: String {
        get { selectedTab.urlText }
        set {
            selectedTab.urlText = newValue
            objectWillChange.send()
        }
    }
    var pageTitle: String { selectedTab.title }
    var canGoBack: Bool { selectedTab.canGoBack }
    var canGoForward: Bool { selectedTab.canGoForward }
    var isLoading: Bool { selectedTab.isLoading }
    var estimatedProgress: Double { selectedTab.estimatedProgress }
    var navigationError: String? { selectedTab.navigationError }
    var detectedMedia: WebBrowserDetectedMedia? { selectedTab.detectedMedia }
    var isPageMuted: Bool { selectedTab.isPageMuted }

    init(captureService: WebBrowserCaptureService? = nil) {
        self.captureService = captureService ?? .shared
        let saved = UserDefaults.standard.string(forKey: Self.lastURLKey)
        let initialURL = (saved?.isEmpty == false) ? saved! : WebBrowserURLResolver.defaultHomeURL.absoluteString
        let initialTab = WebBrowserTab(initialURLString: initialURL, title: "Web Browser")
        self.tabs = [initialTab]
        self.selectedTabID = initialTab.id

        self.captureService.registerTab(initialTab.id, title: initialTab.title)
        self.captureService.setPrimaryOutputTab(initialTab.id)

        observeSelectedTab()
        observeDecks()
    }

    // MARK: - Tab Management

    @discardableResult
    func openNewTab(
        url: URL? = nil,
        select: Bool = true,
        focusAddressBar: Bool = false
    ) -> WebBrowserTab {
        let initialURLString = url?.absoluteString ?? WebBrowserURLResolver.defaultHomeURL.absoluteString
        let title = url?.host ?? "New Tab"
        let tab = WebBrowserTab(initialURLString: initialURLString, title: title)
        tabs.append(tab)
        captureService.registerTab(tab.id, title: tab.title)
        if select {
            selectTab(tab.id)
        }
        if focusAddressBar {
            addressBarFocusTrigger &+= 1
        }
        return tab
    }

    func selectTab(_ id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        if selectedTabID != id {
            let previousTab = selectedTab
            previousTab.endSpeedNudge()
            previousTab.cueRelease()
            isEditingAddressBar = false
            selectedTabID = id
            observeSelectedTab()
            captureService.setPrimaryOutputTab(id)
            selectedTab.requestMirrorRefresh()
            // Switching tabs never changes any Deck's bound tab.
        }
    }

    func selectTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        selectTab(tabs[index].id)
    }

    func selectNextTab() {
        guard tabs.count > 1,
              let idx = tabs.firstIndex(where: { $0.id == selectedTabID }) else { return }
        selectTab(tabs[(idx + 1) % tabs.count].id)
    }

    func selectPreviousTab() {
        guard tabs.count > 1,
              let idx = tabs.firstIndex(where: { $0.id == selectedTabID }) else { return }
        selectTab(tabs[(idx - 1 + tabs.count) % tabs.count].id)
    }

    @discardableResult
    func duplicateTab(_ id: UUID) -> WebBrowserTab? {
        guard let source = tabs.first(where: { $0.id == id }) else { return nil }
        let url = source.currentURL ?? WebBrowserURLResolver.resolve(source.urlText)
        let copy = WebBrowserTab(
            initialURLString: url?.absoluteString ?? WebBrowserURLResolver.defaultHomeURL.absoluteString,
            title: source.title
        )
        copy.sourceMode = source.sourceMode
        copy.isLooping = source.isLooping
        if let idx = tabs.firstIndex(where: { $0.id == id }) {
            tabs.insert(copy, at: idx + 1)
        } else {
            tabs.append(copy)
        }
        captureService.registerTab(copy.id, title: copy.title)
        selectTab(copy.id)
        return copy
    }

    /// Closes the specified tab. Returns `false` if it was the last tab (caller may close the window).
    @discardableResult
    func closeTab(_ id: UUID) -> Bool {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return true }
        guard tabs.count > 1 else { return false }

        let closing = tabs[idx]
        closing.pauseAllMedia()
        disconnectDecks(boundTo: id)
        captureService.removeTab(id)
        tabs.remove(at: idx)

        if selectedTabID == id {
            let nextIdx = min(idx, tabs.count - 1)
            selectedTabID = tabs[nextIdx].id
            observeSelectedTab()
        }
        captureService.setPrimaryOutputTab(selectedTabID)
        return true
    }

    func closeOtherTabs(keeping id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        for tab in tabs where tab.id != id {
            tab.pauseAllMedia()
            disconnectDecks(boundTo: tab.id)
            captureService.removeTab(tab.id)
        }
        tabs.removeAll { $0.id != id }
        if selectedTabID != id {
            selectedTabID = id
            observeSelectedTab()
        }
        captureService.setPrimaryOutputTab(id)
    }

    // MARK: - Selected Tab Navigation & Media Actions

    func loadInputURL() {
        guard let url = WebBrowserURLResolver.resolve(selectedTab.urlText) else { return }
        load(url: url)
    }

    func load(url: URL) {
        UserDefaults.standard.set(url.absoluteString, forKey: Self.lastURLKey)
        selectedTab.load(url: url)
    }

    // MARK: - Bookmarks

    /// The page in the selected tab that can be bookmarked (http/https only).
    var bookmarkablePage: WebBrowserBookmarkablePage? {
        guard let url = selectedTab.currentURL,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        let title = selectedTab.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = Self.isPlaceholderTitle(title, for: url)
            ? (WebBrowserBookmark.displayHost(for: url) ?? url.absoluteString)
            : title
        return WebBrowserBookmarkablePage(title: name, url: url)
    }

    /// Titles a tab shows before its page reports one: the window or new-tab name, or the
    /// address itself (new tabs and popups start with the host; Chromium uses the URL for pages
    /// without a <title>).
    nonisolated static func isPlaceholderTitle(_ title: String, for url: URL) -> Bool {
        if title.isEmpty || title == "Web Browser" || title == "New Tab" { return true }
        let lowered = title.lowercased()
        if let host = url.host?.lowercased(), lowered == host { return true }
        let absolute = url.absoluteString.lowercased()
        let withoutScheme = absolute.components(separatedBy: "://").dropFirst().joined(separator: "://")
        return lowered == absolute || lowered == withoutScheme
            || lowered + "/" == withoutScheme || lowered + "/" == absolute
    }

    /// Bookmarks the selected tab's page (or returns its existing bookmark).
    @discardableResult
    func bookmarkCurrentPage(in store: WebBrowserBookmarkStore) -> WebBrowserBookmark? {
        guard let page = bookmarkablePage else { return nil }
        return store.addBookmark(title: page.title, url: page.url)
    }

    func openBookmark(_ bookmark: WebBrowserBookmark, inNewTab: Bool) {
        guard let url = bookmark.url else { return }
        if inNewTab {
            openNewTab(url: url, select: true)
        } else {
            load(url: url)
        }
    }

    func goBack() { selectedTab.goBack() }
    func goForward() { selectedTab.goForward() }
    func reloadOrStop() { selectedTab.reloadOrStop() }
    func togglePlayPause() { selectedTab.togglePlayPause() }
    func toggleMute() { selectedTab.toggleMute() }
    func setVolume(_ value: Double) { selectedTab.setVolume(value) }
    func toggleLoop() { selectedTab.toggleLoop() }
    func seek(toNormalized normalized: Double) { selectedTab.seek(toNormalized: normalized) }
    func seekBy(_ deltaSeconds: Double) { selectedTab.seekBy(deltaSeconds) }
    func cuePress() { selectedTab.cuePress() }
    func cueRelease() { selectedTab.cueRelease() }
    func setCuePointHere() { selectedTab.setCuePointHere() }
    func setPlaybackRate(_ rate: Double) { selectedTab.setPlaybackRate(rate) }
    func resetPlaybackRate() { selectedTab.resetPlaybackRate() }
    func beginSpeedNudge(_ rate: Double) { selectedTab.beginSpeedNudge(rate) }
    func endSpeedNudge() { selectedTab.endSpeedNudge() }
    func cycleDetectedSource() { selectedTab.cycleDetectedSource() }

    func setSelectedTabSourceMode(_ mode: WebBrowserSourceMode) {
        let tab = selectedTab
        if tab.sourceMode != mode {
            tab.sourceMode = mode
            tab.applySourceMode()
        }
    }

    func pauseAllMedia() {
        for tab in tabs {
            tab.pauseAllMedia()
        }
    }

    func resetSessionState() {
        let lastURL = selectedTab.currentURL?.absoluteString
            ?? UserDefaults.standard.string(forKey: Self.lastURLKey)
            ?? WebBrowserURLResolver.defaultHomeURL.absoluteString
        let cleanTab = WebBrowserTab(initialURLString: lastURL, title: "Web Browser")
        tabs = [cleanTab]
        selectedTabID = cleanTab.id
        isEditingAddressBar = false
        observeSelectedTab()
    }

    func registerAllTabsWithCaptureService() {
        for tab in tabs {
            captureService.registerTab(tab.id, title: tab.title)
        }
        captureService.setPrimaryOutputTab(selectedTabID)
    }

    // MARK: - Per-Tab Browser Engine Event Sync

    func attachPageController(_ controller: any WebBrowserPageController, for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        // Runs inside SwiftUI's makeNSView/updateNSView, so it must not publish capture state; tabs are
        // already registered when created and when the window opens (registerAllTabsWithCaptureService).
        tab.pageController = controller
        tab.applyMuteOverrideIfNeeded()
    }

    func detachPageController(_ controller: any WebBrowserPageController, for tabID: UUID) {
        if let tab = tabs.first(where: { $0.id == tabID }), tab.pageController === controller {
            tab.pageController = nil
        }
    }

    func handleLoadingStateChange(
        isLoading: Bool,
        canGoBack: Bool,
        canGoForward: Bool,
        for tabID: UUID
    ) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.isLoading = isLoading
        tab.canGoBack = canGoBack
        tab.canGoForward = canGoForward
    }

    func handleAddressChange(_ urlString: String, for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }),
              !urlString.isEmpty,
              let url = URL(string: urlString) else { return }
        // SPA navigations (e.g. YouTube video → video) change the address without a
        // main-frame load start, so drop the previous video's CUE point here too.
        if let previous = tab.currentURL, !Self.isSameDocument(previous, url) {
            tab.resetCueState()
        }
        tab.currentURL = url
        if !(tabID == selectedTabID && isEditingAddressBar) {
            tab.urlText = urlString
        }
        if tabID == selectedTabID {
            UserDefaults.standard.set(urlString, forKey: Self.lastURLKey)
        }
    }

    /// `true` when two URLs differ at most by fragment (in-page anchor jumps).
    nonisolated static func isSameDocument(_ lhs: URL, _ rhs: URL) -> Bool {
        func stripped(_ url: URL) -> String {
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                return url.absoluteString
            }
            components.fragment = nil
            return components.string ?? url.absoluteString
        }
        return stripped(lhs) == stripped(rhs)
    }

    func handleTitleChange(_ title: String, for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? (tab.currentURL?.host ?? "Web Browser") : trimmed
        if tab.title != resolved {
            tab.title = resolved
            captureService.updateTitle(resolved, for: tabID)
        }
    }

    func handleFaviconChange(_ urls: [String], for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }),
              let iconURL = urls.lazy.compactMap({ URL(string: $0) }).first else { return }
        WebBrowserFaviconStore.shared.noteIconURL(iconURL, forPage: tab.currentURL)
    }

    func handleProgressChange(_ progress: Double, for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.estimatedProgress = max(0, min(1, progress))
    }

    func handleNavigationStart(for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.navigationError = nil
        tab.detectedMedia = nil
        tab.resetCueState()
        tab.clearActiveSpeedNudge()
        tab.resetCaptureGeometryCache()
        captureService.updateExpectedSource(for: tabID, width: 0, height: 0, hasSource: false, corsBlocked: false)
    }

    func handleNavigationFinish(for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.applyMuteOverrideIfNeeded()
        tab.applyLoopOverrideIfNeeded()
        tab.requestMirrorRefresh()
    }

    func handleNavigationFailureMessage(_ message: String, for tabID: UUID) {
        tabs.first(where: { $0.id == tabID })?.navigationError = message
    }

    func handleTrackerMessage(_ body: Any, for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }),
              let dict = body as? [String: Any] else { return }
        let found = (dict["found"] as? Bool) ?? false
        let corsBlocked = (dict["corsBlocked"] as? Bool) ?? false

        guard found else {
            if tab.detectedMedia != nil {
                tab.detectedMedia = nil
            }
            if tab.shouldNotifyCaptureService(width: 0, height: 0, hasSource: false, corsBlocked: false) {
                captureService.updateExpectedSource(for: tabID, width: 0, height: 0, hasSource: false, corsBlocked: false)
            }
            return
        }

        let modeStr = (dict["mode"] as? String) ?? "video"
        let mode = WebBrowserSourceMode(rawValue: modeStr) ?? .video
        let width = (dict["sourceWidth"] as? NSNumber)?.intValue ?? 0
        let height = (dict["sourceHeight"] as? NSNumber)?.intValue ?? 0
        let volume = (dict["volume"] as? NSNumber)?.doubleValue ?? 1.0
        let playbackRate = (dict["playbackRate"] as? NSNumber)?.doubleValue ?? 1.0
        let isLooping = (dict["isLooping"] as? Bool) ?? tab.isLooping
        let rawCurrentTime = max(0, (dict["currentTime"] as? NSNumber)?.doubleValue ?? 0)
        let duration = max(0, (dict["duration"] as? NSNumber)?.doubleValue ?? 0)
        let isLive = (dict["isLive"] as? Bool) ?? (duration <= 0)
        let isAdPlaying = (dict["isAdPlaying"] as? Bool) ?? false
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let resolvedTime = mode == .video ? tab.resolvedTelemetryCurrentTime(rawCurrentTime, nowNs: nowNs) : 0
        let previousMedia = tab.detectedMedia

        let info = WebBrowserDetectedMedia(
            sourceMode: mode,
            sourceWidth: width,
            sourceHeight: height,
            isPlaying: (dict["isPlaying"] as? Bool) ?? false,
            isMuted: (dict["isMuted"] as? Bool) ?? false,
            volume: max(0, min(1, volume)),
            isLooping: isLooping,
            playbackRate: playbackRate,
            currentTime: resolvedTime,
            duration: duration,
            isLiveStream: isLive,
            isAdPlaying: mode == .video && isAdPlaying,
            sourceCount: max(1, (dict["count"] as? NSNumber)?.intValue ?? 1),
            activeIndex: max(0, (dict["activeIndex"] as? NSNumber)?.intValue ?? 0),
            isCORSBlocked: corsBlocked
        )

        if tab.detectedMedia != info {
            tab.detectedMedia = info
        }
        if mode == .video {
            if tab.shouldAcceptTelemetryVolume(nowNs: nowNs) {
                tab.syncVolumeFromTelemetry(info.volume)
            }
            if tab.shouldAcceptTelemetryRate(nowNs: nowNs), abs(tab.playbackRate - info.playbackRate) > 0.01 {
                tab.playbackRate = info.playbackRate
            }
            // Swift `tab.isLooping` is authoritative per tab; push it to newly detected videos
            // or if the injected script booted with a different default after navigation.
            if previousMedia?.sourceMode != .video || info.isLooping != tab.isLooping {
                tab.applyLoopOverrideIfNeeded()
            }
            if info.duration > 0 && tab.cuePointSeconds > info.duration {
                tab.cuePointSeconds = 0
            }
        }

        let hasSource = width > 0 && height > 0
        if tab.shouldNotifyCaptureService(width: width, height: height, hasSource: hasSource, corsBlocked: corsBlocked) {
            if hasSource {
                tab.pageController?.updateMirrorSize(width: width, height: height)
            }
            captureService.updateExpectedSource(
                for: tabID,
                width: width,
                height: height,
                hasSource: hasSource,
                corsBlocked: corsBlocked
            )
        }
    }

    // MARK: - Deck Routing (Per-Tab Persistent Binding)

    /// Routes the currently selected tab to `deckNumber`.
    /// - If `deckNumber` is already bound to the selected tab: disconnects `deckNumber`.
    /// - If `deckNumber` is unbound OR bound to another tab: binds `deckNumber` to the selected tab.
    func toggleDeckRouting(_ deckNumber: Int) {
        guard let deck = PlaylistViewModel.shared.activeDecks[deckNumber] else { return }
        let targetTab = selectedTab

        if deck.browserInputActive && deck.browserInputTabID == targetTab.id {
            deck.disconnectBrowserInput()
        } else {
            captureService.registerTab(targetTab.id, title: targetTab.title)
            if deck.connectBrowserInput(tabID: targetTab.id, title: targetTab.title) {
                targetTab.requestMirrorRefresh()
            }
        }
    }

    func disconnectDecks(boundTo tabID: UUID) {
        for deck in PlaylistViewModel.shared.activeDecks.values
        where deck.browserInputActive && deck.browserInputTabID == tabID {
            deck.disconnectBrowserInput()
        }
    }

    func disconnectAllDecks() {
        for deck in PlaylistViewModel.shared.activeDecks.values where deck.browserInputActive {
            deck.disconnectBrowserInput()
        }
    }

    // MARK: - Observers

    private func observeSelectedTab() {
        selectedTabObserver = selectedTab.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
    }

    private func observeDecks() {
        PlaylistViewModel.shared.$activeDecks
            .sink { [weak self] decks in
                self?.syncDeckObservers(decks: decks)
            }
            .store(in: &cancellables)
        syncDeckObservers(decks: PlaylistViewModel.shared.activeDecks)
    }

    private func syncDeckObservers(decks: [Int: PlayerViewModel]) {
        availableDeckNumbers = decks.keys.sorted()

        for number in deckBrowserObservers.keys where decks[number] == nil {
            deckBrowserObservers.removeValue(forKey: number)
        }

        for (number, deck) in decks where deckBrowserObservers[number] == nil {
            deckBrowserObservers[number] = Publishers.CombineLatest(
                deck.$browserInputActive,
                deck.$browserInputTabID
            )
            .sink { [weak self] isActive, tabID in
                guard let self else { return }
                var updated = self.deckTabAssignments
                if isActive, let tabID {
                    updated[number] = tabID
                } else {
                    updated.removeValue(forKey: number)
                }
                if self.deckTabAssignments != updated {
                    self.deckTabAssignments = updated
                }
            }
        }
        refreshDeckAssignments(from: decks)
    }

    private func refreshDeckAssignments(from decks: [Int: PlayerViewModel]? = nil) {
        let active = decks ?? PlaylistViewModel.shared.activeDecks
        var assignments: [Int: UUID] = [:]
        for (number, deck) in active where deck.browserInputActive {
            if let tabID = deck.browserInputTabID {
                assignments[number] = tabID
            }
        }
        if deckTabAssignments != assignments {
            deckTabAssignments = assignments
        }
    }
}
