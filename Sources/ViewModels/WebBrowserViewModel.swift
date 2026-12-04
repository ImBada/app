import Combine
import Foundation
import WebKit

/// Normalizes address bar input (full URLs, bare hostnames, localhost, or search terms).
enum WebBrowserURLResolver {
    static let defaultHomeURL = URL(string: "https://www.youtube.com")!

    static func resolve(_ rawInput: String) -> URL? {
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

        var components = URLComponents(string: "https://www.google.com/search")
        components?.queryItems = [URLQueryItem(name: "q", value: trimmed)]
        return components?.url
    }
}

struct WebBrowserPreset: Identifiable, Hashable {
    let id: String
    let title: String
    let urlString: String
    let systemImage: String

    static let defaults: [WebBrowserPreset] = [
        WebBrowserPreset(id: "youtube", title: "YouTube", urlString: "https://www.youtube.com", systemImage: "play.rectangle"),
        WebBrowserPreset(id: "twitch", title: "Twitch", urlString: "https://www.twitch.tv", systemImage: "dot.radiowaves.left.and.right"),
        WebBrowserPreset(id: "vimeo", title: "Vimeo", urlString: "https://vimeo.com", systemImage: "film"),
        WebBrowserPreset(id: "shadertoy", title: "Shadertoy", urlString: "https://www.shadertoy.com", systemImage: "sparkles"),
        WebBrowserPreset(id: "bilibili", title: "Bilibili", urlString: "https://www.bilibili.com", systemImage: "tv"),
    ]
}

struct WebBrowserDetectedMedia: Equatable {
    let sourceMode: WebBrowserSourceMode
    let sourceWidth: Int
    let sourceHeight: Int
    let isPlaying: Bool
    let isMuted: Bool
    let playbackRate: Double
    let sourceCount: Int
    let activeIndex: Int
    let isCORSBlocked: Bool

    var resolutionLabel: String? {
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }
        return "\(sourceWidth)×\(sourceHeight)"
    }
}

/// JavaScript injected into the embedded WKWebView.
/// Mirrors the active `<video>` (or `<canvas>`) directly onto a tiny, invisible
/// WebGL2 `<canvas>` whose backing store is sized to the full native source
/// resolution (`video.videoWidth × video.videoHeight`). WebKit hands that canvas's
/// `IOSurface` directly to the host process's `WKCompositingLayer`, allowing
/// zero-copy GPU texture extraction without ScreenCaptureKit or UI overlays.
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
      let activeVideo = null;
      let activeVideoCallbackId = null;
      let rafId = null;
      let forceMuteState = null;
      let lastSignature = '';
      let lastCORSBlocked = false;

      // Persistent offscreen-styled WebGL2 mirror canvas (7x5 CSS px, nearly invisible)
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

      function ensureMirrorGL() {
        if (gl && gl.isContextLost && gl.isContextLost()) {
          resetMirrorGL();
        }
        if (!mirrorCanvas) {
          mirrorCanvas = document.createElement('canvas');
          mirrorCanvas.id = MIRROR_ID;
          mirrorCanvas.width = 2;
          mirrorCanvas.height = 2;
          mirrorCanvas.style.cssText =
            'position:fixed;left:0;top:0;width:7px;height:5px;opacity:0.004;pointer-events:none;z-index:2147483647;';
          mirrorCanvas.addEventListener('webglcontextlost', (e) => {
            e.preventDefault();
            gl = null;
            program = null;
            texture = null;
          }, false);
        }
        if (!mirrorCanvas.isConnected && document.documentElement) {
          document.documentElement.appendChild(mirrorCanvas);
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
            uv = vec2(p.x * 0.5 + 0.5, p.y * 0.5 + 0.5);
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

      function getVideoCandidates() {
        const raw = [];
        collectElements(document, 'VIDEO', raw);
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
        const raw = [];
        collectElements(document, 'CANVAS', raw);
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

        // Upload current frame immediately (covers paused & newly loaded videos)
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
            const picked = pickCandidate();
            if (picked.candidate) {
              blitElement(picked.candidate.el, picked.candidate.width, picked.candidate.height);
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

      function report(force) {
        const picked = pickCandidate();
        let payload;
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
            attachVideoCallback(v);
            if (!v.requestVideoFrameCallback) ensureCanvasLoop();
            const reportedW = (gl && gl.drawingBufferWidth > 2) ? gl.drawingBufferWidth : targetW;
            const reportedH = (gl && gl.drawingBufferHeight > 2) ? gl.drawingBufferHeight : targetH;
            payload = {
              found: true,
              mode: 'video',
              sourceWidth: reportedW,
              sourceHeight: reportedH,
              isPlaying: c.playing,
              isMuted: !!v.muted || v.volume === 0,
              playbackRate: Number(v.playbackRate) || 1.0,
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
              playbackRate: 1.0,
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
          window.webkit.messageHandlers.vjdeckVideoTracker.postMessage(payload);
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

      window.__vjdeckTogglePlayPause = function() {
        const list = getVideoCandidates();
        if (!list.length) return;
        const v = (pinnedElement && pinnedElement.tagName === 'VIDEO') ? pinnedElement : list[0].el;
        if (v.paused) {
          const p = v.play();
          if (p && p.catch) p.catch(() => {});
        } else {
          v.pause();
        }
        setTimeout(() => report(true), 60);
      };

      window.__vjdeckSetMuted = function(muted) {
        const shouldMute = !!muted;
        // Only enforce mute override when app-level mute is ON; when OFF, let
        // the page's own player controls manage mute state freely.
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
        const list = getVideoCandidates();
        if (!list.length) return;
        const v = (pinnedElement && pinnedElement.tagName === 'VIDEO') ? pinnedElement : list[0].el;
        const r = Math.max(0.25, Math.min(4.0, Number(rate) || 1.0));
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

      // Update immediately on playback/seek/resolution changes (including paused scrubbing)
      ['play', 'pause', 'playing', 'ended', 'loadedmetadata', 'loadeddata', 'canplay', 'seeked', 'resize', 'ratechange', 'volumechange'].forEach(evt => {
        document.addEventListener(evt, (e) => {
          if (sourceMode === 'video' && e.target && e.target.tagName === 'VIDEO') {
            const v = e.target;
            if (v === activeVideo && v.readyState >= 2 && v.videoWidth > 0 && v.videoHeight > 0) {
              blitElement(v, v.videoWidth, v.videoHeight);
            }
          }
          report(false);
        }, true);
      });

      setInterval(() => report(false), 300);
      report(true);
    })();
    """#
}

/// Drives the embedded Web Browser window, navigation, native GPU mirror script,
/// and one-click live routing into VJDeck decks.
@MainActor
final class WebBrowserViewModel: ObservableObject {
    private static let lastURLKey = "webBrowserLastURL"
    static let safariUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.4 Safari/605.1.15"

    @Published var urlText: String
    @Published private(set) var currentURL: URL?
    @Published private(set) var pageTitle: String = "Web Browser"
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var isLoading = false
    @Published private(set) var estimatedProgress: Double = 0
    @Published private(set) var navigationError: String?
    @Published private(set) var detectedMedia: WebBrowserDetectedMedia?
    @Published var isPageMuted = false
    @Published var showMiniPreview = false
    var isEditingAddressBar = false

    @Published private(set) var availableDeckNumbers: [Int] = []
    @Published private(set) var routedDeckNumbers: Set<Int> = []

    weak var webView: WKWebView?
    let captureService: WebBrowserCaptureService
    private var cancellables = Set<AnyCancellable>()
    private var deckBrowserObservers: [Int: AnyCancellable] = [:]

    init(captureService: WebBrowserCaptureService? = nil) {
        self.captureService = captureService ?? .shared
        let saved = UserDefaults.standard.string(forKey: Self.lastURLKey)
        self.urlText = saved?.isEmpty == false ? saved! : WebBrowserURLResolver.defaultHomeURL.absoluteString

        observeDecks()
        observeSourceMode()
    }

    // MARK: - Navigation

    func loadInitialPageIfNeeded() {
        guard let webView, webView.url == nil else { return }
        if let url = WebBrowserURLResolver.resolve(urlText) ?? Optional(WebBrowserURLResolver.defaultHomeURL) {
            load(url: url)
        }
    }

    func loadInputURL() {
        guard let url = WebBrowserURLResolver.resolve(urlText) else { return }
        load(url: url)
    }

    func load(url: URL) {
        navigationError = nil
        urlText = url.absoluteString
        UserDefaults.standard.set(url.absoluteString, forKey: Self.lastURLKey)
        webView?.load(URLRequest(url: url))
    }

    func goBack() {
        webView?.goBack()
    }

    func goForward() {
        webView?.goForward()
    }

    func reloadOrStop() {
        guard let webView else { return }
        if isLoading {
            webView.stopLoading()
        } else if webView.url != nil {
            navigationError = nil
            webView.reload()
        } else {
            loadInputURL()
        }
    }

    // MARK: - Page Media Controls

    func togglePlayPause() {
        webView?.evaluateJavaScript("window.__vjdeckTogglePlayPause && window.__vjdeckTogglePlayPause();")
    }

    func toggleMute() {
        isPageMuted.toggle()
        let jsBool = isPageMuted ? "true" : "false"
        webView?.evaluateJavaScript("window.__vjdeckSetMuted && window.__vjdeckSetMuted(\(jsBool));")
    }

    /// Re-applies app-level mute after navigation only when toolbar mute is ON,
    /// so sites' own mute buttons aren't overridden when toolbar mute is OFF.
    func applyMuteOverrideIfNeeded() {
        guard isPageMuted else { return }
        webView?.evaluateJavaScript("window.__vjdeckSetMuted && window.__vjdeckSetMuted(true);")
    }

    func handleNavigationStart() {
        navigationError = nil
        detectedMedia = nil
        captureService.updateExpectedSource(width: 0, height: 0, hasSource: false, corsBlocked: false)
    }

    func resetSessionState() {
        detectedMedia = nil
        canGoBack = false
        canGoForward = false
        isLoading = false
        estimatedProgress = 0
        navigationError = nil
        isEditingAddressBar = false
    }

    func applySourceMode() {
        let modeStr = captureService.sourceMode.rawValue
        webView?.evaluateJavaScript("window.__vjdeckSetSourceMode && window.__vjdeckSetSourceMode('\(modeStr)');")
    }

    func setPlaybackRate(_ rate: Double) {
        webView?.evaluateJavaScript("window.__vjdeckSetPlaybackRate && window.__vjdeckSetPlaybackRate(\(rate));")
    }

    func cycleDetectedSource() {
        webView?.evaluateJavaScript("window.__vjdeckSelectNextSource && window.__vjdeckSelectNextSource();")
    }

    func pauseAllMedia() {
        webView?.evaluateJavaScript("window.__vjdeckPauseAll && window.__vjdeckPauseAll();")
    }

    func requestMirrorRefresh() {
        applySourceMode()
        webView?.evaluateJavaScript("window.__vjdeckForceReport && window.__vjdeckForceReport();")
    }

    // MARK: - WebView Event Sync

    func syncNavigationState(from webView: WKWebView) {
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        isLoading = webView.isLoading
        estimatedProgress = webView.estimatedProgress

        if let url = webView.url {
            currentURL = url
            if !url.absoluteString.isEmpty {
                if !isEditingAddressBar {
                    urlText = url.absoluteString
                }
                UserDefaults.standard.set(url.absoluteString, forKey: Self.lastURLKey)
            }
        }

        let trimmedTitle = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedTitle = trimmedTitle.isEmpty
            ? (webView.url?.host ?? "Web Browser")
            : trimmedTitle
        if pageTitle != resolvedTitle {
            pageTitle = resolvedTitle
            captureService.pageTitle = resolvedTitle
        }
    }

    func handleNavigationFailure(_ error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
            return
        }
        navigationError = error.localizedDescription
    }

    func handleTrackerMessage(_ body: Any) {
        guard let dict = body as? [String: Any] else { return }
        let found = (dict["found"] as? Bool) ?? false
        let corsBlocked = (dict["corsBlocked"] as? Bool) ?? false

        guard found else {
            if detectedMedia != nil {
                detectedMedia = nil
            }
            captureService.updateExpectedSource(width: 0, height: 0, hasSource: false, corsBlocked: false)
            return
        }

        let modeStr = (dict["mode"] as? String) ?? "video"
        let mode = WebBrowserSourceMode(rawValue: modeStr) ?? .video
        let width = (dict["sourceWidth"] as? NSNumber)?.intValue ?? 0
        let height = (dict["sourceHeight"] as? NSNumber)?.intValue ?? 0

        let info = WebBrowserDetectedMedia(
            sourceMode: mode,
            sourceWidth: width,
            sourceHeight: height,
            isPlaying: (dict["isPlaying"] as? Bool) ?? false,
            isMuted: (dict["isMuted"] as? Bool) ?? false,
            playbackRate: (dict["playbackRate"] as? NSNumber)?.doubleValue ?? 1.0,
            sourceCount: max(1, (dict["count"] as? NSNumber)?.intValue ?? 1),
            activeIndex: max(0, (dict["activeIndex"] as? NSNumber)?.intValue ?? 0),
            isCORSBlocked: corsBlocked
        )

        if detectedMedia != info {
            detectedMedia = info
        }
        captureService.updateExpectedSource(
            width: width,
            height: height,
            hasSource: width > 0 && height > 0,
            corsBlocked: corsBlocked
        )
    }

    // MARK: - Deck Routing

    func toggleDeckRouting(_ deckNumber: Int) {
        guard let deck = PlaylistViewModel.shared.activeDecks[deckNumber] else { return }
        if deck.browserInputActive {
            deck.disconnectBrowserInput()
        } else {
            deck.connectBrowserInput()
        }
    }

    func disconnectAllDecks() {
        for deck in PlaylistViewModel.shared.activeDecks.values where deck.browserInputActive {
            deck.disconnectBrowserInput()
        }
    }

    private func observeSourceMode() {
        captureService.$sourceMode
            .dropFirst()
            .sink { [weak self] _ in
                self?.applySourceMode()
            }
            .store(in: &cancellables)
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
            deckBrowserObservers[number] = deck.$browserInputActive
                .sink { [weak self] isActive in
                    guard let self else { return }
                    var updated = self.routedDeckNumbers
                    if isActive {
                        updated.insert(number)
                    } else {
                        updated.remove(number)
                    }
                    if self.routedDeckNumbers != updated {
                        self.routedDeckNumbers = updated
                    }
                }
        }
        refreshRoutedDecks(from: decks)
    }

    private func refreshRoutedDecks(from decks: [Int: PlayerViewModel]? = nil) {
        let active = decks ?? PlaylistViewModel.shared.activeDecks
        let routed = Set(active.compactMap { number, deck in
            deck.browserInputActive ? number : nil
        })
        if routedDeckNumbers != routed {
            routedDeckNumbers = routed
        }
    }
}
