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

/// Represents a single browser tab with its own navigation history, media state,
/// source mode (`Video` / `Canvas`), mute override, and live `WKWebView`.
@MainActor
final class WebBrowserTab: Identifiable, ObservableObject {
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
    @Published var sourceMode: WebBrowserSourceMode = .video

    weak var webView: WKWebView?

    init(
        id: UUID = UUID(),
        initialURLString: String = WebBrowserURLResolver.defaultHomeURL.absoluteString,
        title: String = "New Tab"
    ) {
        self.id = id
        self.urlText = initialURLString
        self.title = title
    }

    func loadInitialPageIfNeeded() {
        guard let webView, webView.url == nil else { return }
        if let url = WebBrowserURLResolver.resolve(urlText) ?? Optional(WebBrowserURLResolver.defaultHomeURL) {
            load(url: url)
        }
    }

    func load(url: URL) {
        navigationError = nil
        urlText = url.absoluteString
        webView?.load(URLRequest(url: url))
    }

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }

    func reloadOrStop() {
        guard let webView else { return }
        if isLoading {
            webView.stopLoading()
        } else if webView.url != nil {
            navigationError = nil
            webView.reload()
        } else if let url = WebBrowserURLResolver.resolve(urlText) {
            load(url: url)
        }
    }

    func togglePlayPause() {
        webView?.evaluateJavaScript("window.__vjdeckTogglePlayPause && window.__vjdeckTogglePlayPause();")
    }

    func setMuted(_ muted: Bool) {
        isPageMuted = muted
        let jsBool = muted ? "true" : "false"
        webView?.evaluateJavaScript("window.__vjdeckSetMuted && window.__vjdeckSetMuted(\(jsBool));")
    }

    func applyMuteOverrideIfNeeded() {
        guard isPageMuted else { return }
        webView?.evaluateJavaScript("window.__vjdeckSetMuted && window.__vjdeckSetMuted(true);")
    }

    func applySourceMode() {
        let modeStr = sourceMode.rawValue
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
}

/// JavaScript injected into each embedded WKWebView tab.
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

/// Manages multiple tabs in the Web Browser window, per-tab WebKit navigation,
/// and independent per-tab Deck 1~4 GPU routing (switching tabs never breaks or
/// reassigns any Deck until the user manually clicks that Deck from another tab).
@MainActor
final class WebBrowserViewModel: ObservableObject {
    private static let lastURLKey = "webBrowserLastURL"
    static let safariUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.4 Safari/605.1.15"

    @Published private(set) var tabs: [WebBrowserTab]
    @Published var selectedTabID: UUID

    @Published var showMiniPreview = false
    @Published var addressBarFocusTrigger: Int = 0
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

    func goBack() { selectedTab.goBack() }
    func goForward() { selectedTab.goForward() }
    func reloadOrStop() { selectedTab.reloadOrStop() }
    func togglePlayPause() { selectedTab.togglePlayPause() }
    func toggleMute() { selectedTab.setMuted(!selectedTab.isPageMuted) }
    func setPlaybackRate(_ rate: Double) { selectedTab.setPlaybackRate(rate) }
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

    // MARK: - Per-Tab WebView Event Sync

    func attachWebView(_ webView: WKWebView, for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.webView = webView
        captureService.registerTab(tabID, title: tab.title)
        captureService.attach(webView: webView, for: tabID)
    }

    func detachWebView(_ webView: WKWebView, for tabID: UUID) {
        captureService.detach(webView: webView, for: tabID)
        if let tab = tabs.first(where: { $0.id == tabID }), tab.webView === webView {
            tab.webView = nil
        }
    }

    func handleNavigationStart(for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.navigationError = nil
        tab.detectedMedia = nil
        captureService.updateExpectedSource(for: tabID, width: 0, height: 0, hasSource: false, corsBlocked: false)
    }

    func handleNavigationFinish(from webView: WKWebView, for tabID: UUID) {
        syncNavigationState(from: webView, for: tabID)
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.applyMuteOverrideIfNeeded()
        tab.requestMirrorRefresh()
    }

    func syncNavigationState(from webView: WKWebView, for tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        tab.canGoBack = webView.canGoBack
        tab.canGoForward = webView.canGoForward
        tab.isLoading = webView.isLoading
        tab.estimatedProgress = webView.estimatedProgress

        if let url = webView.url {
            tab.currentURL = url
            if !url.absoluteString.isEmpty {
                if !(tabID == selectedTabID && isEditingAddressBar) {
                    tab.urlText = url.absoluteString
                }
                if tabID == selectedTabID {
                    UserDefaults.standard.set(url.absoluteString, forKey: Self.lastURLKey)
                }
            }
        }

        let trimmedTitle = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedTitle = trimmedTitle.isEmpty
            ? (webView.url?.host ?? "Web Browser")
            : trimmedTitle
        if tab.title != resolvedTitle {
            tab.title = resolvedTitle
            captureService.updateTitle(resolvedTitle, for: tabID)
        }
    }

    func handleNavigationFailure(_ error: Error, for tabID: UUID) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
            return
        }
        tabs.first(where: { $0.id == tabID })?.navigationError = error.localizedDescription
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
            captureService.updateExpectedSource(for: tabID, width: 0, height: 0, hasSource: false, corsBlocked: false)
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

        if tab.detectedMedia != info {
            tab.detectedMedia = info
        }
        captureService.updateExpectedSource(
            for: tabID,
            width: width,
            height: height,
            hasSource: width > 0 && height > 0,
            corsBlocked: corsBlocked
        )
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
