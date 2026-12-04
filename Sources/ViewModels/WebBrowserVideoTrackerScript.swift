import Foundation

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

      // Audible state for the tab's speaker icon (CEF does not expose Chromium's). Counts media
      // elements seen playing (play events, play() calls, and a scan of what is already in the page,
      // since this script is injected at load end) and started WebAudio sources until they end.
      const seenMedia = new Set();
      const liveAudioSources = new Set();
      function noteMedia(el) {
        if (el instanceof HTMLMediaElement) seenMedia.add(el);
      }
      try { document.querySelectorAll('video, audio').forEach(noteMedia); } catch (_) {}
      document.addEventListener('play', (e) => noteMedia(e.target), true);
      try {
        const mediaProto = HTMLMediaElement.prototype;
        const nativePlay = mediaProto.play;
        mediaProto.play = function() {
          noteMedia(this);
          return nativePlay.apply(this, arguments);
        };
      } catch (_) {}
      // AudioBufferSourceNode declares its own start() (with offset/duration), shadowing the one on
      // AudioScheduledSourceNode that oscillators and constant sources use, so wrap both.
      function wrapSourceStart(proto) {
        if (!proto || !Object.prototype.hasOwnProperty.call(proto, 'start')) return;
        const nativeStart = proto.start;
        proto.start = function() {
          const result = nativeStart.apply(this, arguments);
          const node = this;
          if (!liveAudioSources.has(node)) {
            liveAudioSources.add(node);
            node.addEventListener('ended', () => liveAudioSources.delete(node), { once: true });
          }
          return result;
        };
      }
      try { wrapSourceStart(window.AudioScheduledSourceNode && AudioScheduledSourceNode.prototype); } catch (_) {}
      try { wrapSourceStart(window.AudioBufferSourceNode && AudioBufferSourceNode.prototype); } catch (_) {}

      // A video without an audio track (silent loops, previews) never counts. Chromium exposes
      // decoded audio bytes; other engines expose audio tracks.
      function hasAudio(m) {
        if (m.tagName !== 'VIDEO') return true;
        if (typeof m.webkitAudioDecodedByteCount === 'number') return m.webkitAudioDecodedByteCount > 0;
        if (m.audioTracks) return m.audioTracks.length > 0;
        return true;
      }

      // Playing with sound, apart from `muted` (which the tab's own mute sets).
      function mediaHasSound(m) {
        return !m.paused && !m.ended && m.volume > 0 && hasAudio(m);
      }

      // `audible`: sound is playing now. `audibleIfUnmuted`: sound would play if the tab's mute
      // (which mutes media elements) were lifted, so unmuting can show the speaker right away.
      function audioState() {
        let audible = false;
        let audibleIfUnmuted = false;
        const media = activeVideo ? [...seenMedia, activeVideo] : seenMedia;
        for (const m of media) {
          if (mediaHasSound(m)) {
            audibleIfUnmuted = true;
            if (!m.muted) audible = true;
          } else if (!m.isConnected && (m.paused || m.ended)) {
            seenMedia.delete(m);
          }
        }
        for (const node of liveAudioSources) {
          const state = node.context ? node.context.state : 'closed';
          if (state === 'running') {
            audible = true;
            audibleIfUnmuted = true;
          } else if (state === 'closed') {
            liveAudioSources.delete(node);
          }
        }
        return { audible, audibleIfUnmuted };
      }

      // Whether the user is typing into the page, so VJDeck's keyboard mappings let the keys
      // through. Follows focus into shadow roots and same-origin frames; a cross-origin frame
      // cannot be inspected and counts as not typing.
      const nonTextInputTypes = new Set([
        'button', 'checkbox', 'color', 'file', 'hidden', 'image', 'radio', 'range', 'reset', 'submit'
      ]);
      function isTextEntryElement(el) {
        if (!el || el.disabled) return false;
        if (el.isContentEditable) return true;
        const tag = el.tagName;
        if (tag === 'TEXTAREA') return !el.readOnly;
        if (tag === 'SELECT') return true;
        if (tag === 'INPUT') {
          return !el.readOnly && !nonTextInputTypes.has(String(el.type || 'text').toLowerCase());
        }
        const role = el.getAttribute ? el.getAttribute('role') : null;
        return role === 'textbox' || role === 'searchbox' || role === 'combobox';
      }
      function isEditingText() {
        if (!document.hasFocus()) return false;
        let el = document.activeElement;
        for (let depth = 0; el && depth < 16; depth++) {
          if (el.shadowRoot && el.shadowRoot.activeElement) {
            el = el.shadowRoot.activeElement;
          } else if (el.tagName === 'IFRAME' || el.tagName === 'FRAME') {
            let inner = null;
            try { inner = el.contentDocument && el.contentDocument.activeElement; } catch (_) {}
            if (!inner) return false;
            el = inner;
          } else {
            break;
          }
        }
        return isTextEntryElement(el);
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

        const audio = audioState();
        payload.audible = audio.audible;
        payload.audibleIfUnmuted = audio.audibleIfUnmuted;
        payload.editingText = isEditingText();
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

      // Focus moves report right away; activeElement settles after focusout and blur.
      const reportFocusChange = () => setTimeout(() => report(false), 0);
      document.addEventListener('focusin', reportFocusChange, true);
      document.addEventListener('focusout', reportFocusChange, true);
      window.addEventListener('focus', reportFocusChange);
      window.addEventListener('blur', reportFocusChange);

      setInterval(() => report(false), 180);
      report(true);
    })();
    """#
}
