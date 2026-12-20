  // Output: shows the picked source in a hidden `__vjdeck_mirror` popup, which CEF renders
  // off-screen and hands to VJDeck as IOSurface frames: a video through its captured stream, or
  // anything else drawn onto a WebGL2 canvas once per frame.

  let mirrorWin = null;
  let mirrorCanvas = null;
  let gl = null;
  let program = null;
  let texture = null;

  // A <video> source is fed to the mirror as a MediaStream track played by a <video> in the
  // popup, so no per-frame copy runs in the page. A WebGL upload in the page's frame callback
  // made the page itself miss video frames (it got 71-86% of what it presented, 99% without
  // the upload). Canvas sources, videos Chrome will not capture (cross-origin without CORS,
  // EME), and videos presenting frames faster than their capture runs still go through WebGL.
  //
  // How Chrome's element capture behaves, and what is done about it:
  // - captureStream() samples at the frame rate the media reports at that moment, or at a
  //   30 fps default while it reports none.
  // - When the element loads new media, the track stays "live" but gets no more frames, and
  //   at `loadedmetadata` Chrome appends a fresh track to every stream ever captured from the
  //   element. That track always samples at 30 fps. It is used for the new media until the
  //   media turns out to present frames faster (60 fps content, or a raised playbackRate);
  //   then the element is captured again, which samples at the media's own rate.
  // - Every capture leaves Chrome's listener on the element for good, and each later load
  //   makes Chrome add a track to each of those streams, which is stopped at once. With 400
  //   captures behind one element a load cost about 5 ms and no long task, so up to
  //   MAX_CAPTURES_PER_ELEMENT are made before the element stays on WebGL.
  // - `addtrack` fires, after the fact, for the tracks a capture starts with too.
  // - A live capture keeps sampling its element, so it is stopped once that element stops
  //   being the source. Audio tracks are never needed.
  const MAX_CAPTURES_PER_ELEMENT = 200;
  const FEED_RATE_CEILING = 60; // fps beyond which a faster capture is not worth having
  const FEED_RATE_SLACK = 3;
  const CHROME_DEFAULT_CAPTURE_RATE = 30;
  const captures = new WeakMap();      // <video> -> capture record, or the attempt that failed
  const captureCounts = new WeakMap(); // <video> -> captures made so far
  const stopWhenHidden = new Set();    // retired tracks a popup <video> still shows
  let feedVideo = null;   // popup <video> on screen
  let pendingFeed = null; // popup <video> that takes over at its first frame
  let capturedSource = null; // page <video> whose capture may be running
  let outputWidth = 0;    // size the mirror last showed a source at
  let outputHeight = 0;

  function stopTrack(track) {
    try { track.stop(); } catch (_) {}
  }

  function shownTrack(el) {
    const stream = el && el.srcObject;
    return (stream && stream.getVideoTracks()[0]) || null;
  }

  function isOnScreen(track) {
    return shownTrack(feedVideo) === track || shownTrack(pendingFeed) === track;
  }

  // Takes `track` out of `stream` and stops it, once no popup <video> shows it any more.
  function retireTrack(stream, track) {
    stream.removeTrack(track);
    if (isOnScreen(track)) stopWhenHidden.add(track);
    else stopTrack(track);
  }

  function sampleRateOf(track) {
    try { return track.getSettings().frameRate || 0; } catch (_) { return 0; }
  }

  function isSameAttempt(failed, v) {
    return failed.src === v.currentSrc && failed.crossOrigin === v.crossOrigin && failed.srcObject === v.srcObject;
  }

  function rememberFailure(v) {
    captures.set(v, { failed: true, src: v.currentSrc, crossOrigin: v.crossOrigin, srcObject: v.srcObject });
  }

  // Stops `v`'s capture (a track still on screen stops once it is replaced).
  function releaseCapture(v) {
    const record = captures.get(v);
    if (!record || record.failed) return;
    captures.delete(v);
    for (const track of record.stream.getTracks()) retireTrack(record.stream, track);
  }

  // Captures `v` afresh, replacing any capture it has. `forRate`: the previous capture sampled
  // too slowly, so this one is taken to run at the media's own rate whatever it reports.
  function captureElement(v, forRate) {
    const made = captureCounts.get(v) || 0;
    if (made >= MAX_CAPTURES_PER_ELEMENT) return null;
    releaseCapture(v);
    let stream = null;
    try {
      if (typeof v.captureStream === 'function') stream = v.captureStream();
    } catch (_) {}
    if (!stream) {
      rememberFailure(v);
      return null;
    }
    captureCounts.set(v, made + 1);
    const startingTracks = new Set(stream.getTracks());
    const track = stream.getVideoTracks().find(t => t.readyState === 'live');
    for (const extra of startingTracks) {
      if (extra !== track) retireTrack(stream, extra);
    }
    const record = track ? {
      stream,
      track,
      src: v.currentSrc,
      srcObject: v.srcObject,
      sampleRate: sampleRateOf(track),
      atMediaRate: false,
      frameCount: 0,
      frameCountAt: 0,
      presentedRate: 0
    } : null;
    if (record) {
      record.atMediaRate = forRate || Math.round(record.sampleRate) !== CHROME_DEFAULT_CAPTURE_RATE;
    }
    stream.addEventListener('addtrack', event => {
      const added = event.track;
      if (startingTracks.has(added)) return;
      if (!record || captures.get(v) !== record || added.kind !== 'video') {
        retireTrack(stream, added);
        return;
      }
      // New media was loaded: show it through the track Chrome added for it.
      const frozen = record.track;
      record.track = added;
      record.src = v.currentSrc;
      record.srcObject = v.srcObject;
      record.sampleRate = sampleRateOf(added);
      record.atMediaRate = false;
      record.frameCountAt = 0;
      record.presentedRate = 0;
      retireTrack(stream, frozen);
    });
    if (!record) {
      rememberFailure(v);
      return null;
    }
    captures.set(v, record);
    return record;
  }

  // Frames per second the element decodes for display, over windows of half a second.
  function notePresentedRate(record, v) {
    const quality = v.getVideoPlaybackQuality ? v.getVideoPlaybackQuality() : null;
    if (!quality) return;
    const now = performance.now();
    const count = quality.totalVideoFrames;
    if (!record.frameCountAt || count < record.frameCount) {
      record.frameCount = count;
      record.frameCountAt = now;
      return;
    }
    const elapsed = now - record.frameCountAt;
    if (elapsed < 500) return;
    record.presentedRate = (count - record.frameCount) * 1000 / elapsed;
    record.frameCount = count;
    record.frameCountAt = now;
  }

  // The live track to feed `v` through, capturing it as needed. Null means `v` is drawn with
  // WebGL for now.
  function feedTrackFor(v) {
    let record = captures.get(v);
    if (record && record.failed) {
      if (isSameAttempt(record, v)) return null;
      captures.delete(v);
      record = null;
    }
    // New media Chrome added no track for (it does not for media it will not capture) leaves
    // the old track live but frozen, hence the source check.
    const current = record && record.track.readyState === 'live' &&
      record.src === v.currentSrc && record.srcObject === v.srcObject;
    if (!current) {
      // An ended video holds its last frame, which WebGL draws once; it is captured again when
      // it plays, rather than at every end.
      if (v.ended) return null;
      record = captureElement(v, false);
      if (!record) return null;
    }
    notePresentedRate(record, v);
    const wanted = Math.min(record.presentedRate, FEED_RATE_CEILING);
    if (wanted <= record.sampleRate + FEED_RATE_SLACK) return record.track;
    if (record.atMediaRate) return null;
    const recaptured = captureElement(v, true);
    return recaptured ? recaptured.track : null;
  }

  function makeFeedElement(track) {
    const el = mirrorWin.document.createElement('video');
    el.muted = true;
    el.autoplay = true;
    el.playsInline = true;
    el.style.cssText = 'position:fixed;inset:0;width:100vw;height:100vh;display:block;object-fit:fill;background:#000;opacity:0;';
    el.srcObject = new MediaStream([track]);
    mirrorWin.document.body.appendChild(el);
    playQuietly(el);
    return el;
  }

  function playQuietly(el) {
    const started = el.play();
    if (started && started.catch) started.catch(() => {});
  }

  // Detaches a popup <video> that is no longer feedVideo or pendingFeed.
  function dropFeedElement(el) {
    if (!el) return;
    const track = shownTrack(el);
    try { el.srcObject = null; } catch (_) {}
    if (el.parentNode) el.parentNode.removeChild(el);
    if (track && stopWhenHidden.has(track) && !isOnScreen(track)) {
      stopWhenHidden.delete(track);
      stopTrack(track);
    }
  }

  // Puts `track` on screen. Whatever is up (the previous feed, or the WebGL canvas beneath)
  // stays until the new element has a frame, so a switch shows no black.
  function showTrack(track) {
    if (shownTrack(feedVideo) === track) {
      const abandoned = pendingFeed;
      pendingFeed = null;
      dropFeedElement(abandoned);
      if (feedVideo.paused) playQuietly(feedVideo);
      return;
    }
    if (shownTrack(pendingFeed) === track) return;
    const abandoned = pendingFeed;
    const incoming = makeFeedElement(track);
    pendingFeed = incoming;
    dropFeedElement(abandoned);
    const takeOver = () => {
      if (pendingFeed !== incoming) return;
      const previous = feedVideo;
      incoming.style.opacity = '1';
      feedVideo = incoming;
      pendingFeed = null;
      dropFeedElement(previous);
    };
    if (incoming.requestVideoFrameCallback) incoming.requestVideoFrameCallback(takeOver);
    else takeOver();
  }

  // Holds the last fed frame, as the WebGL canvas holds its last draw, when there is no
  // source to show.
  function freezeFeed() {
    const abandoned = pendingFeed;
    pendingFeed = null;
    dropFeedElement(abandoned);
    if (feedVideo && !feedVideo.paused) feedVideo.pause();
  }

  // Removes the feed, uncovering the WebGL canvas.
  function hideFeed() {
    const elements = [pendingFeed, feedVideo];
    pendingFeed = null;
    feedVideo = null;
    for (const el of elements) dropFeedElement(el);
  }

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
    closePreviewAtlasWindow();
    hideFeed();
    resetMirrorGL();
    if (mirrorWin && !mirrorWin.closed) {
      try { mirrorWin.close(); } catch (_) {}
    }
    mirrorWin = null;
  }

  window.addEventListener('pagehide', closeMirrorWindow);
  window.addEventListener('beforeunload', closeMirrorWindow);

  // Opens the mirror popup and its canvas. The canvas is the bottom layer; a feed <video>
  // covers it.
  function ensureMirrorWindow() {
    if (mirrorWin && mirrorWin.closed) {
      mirrorWin = null;
      hideFeed();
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
      mdoc.body.insertBefore(mirrorCanvas, mdoc.body.firstChild);
    }
    return true;
  }

  function ensureMirrorGL() {
    if (gl && gl.isContextLost && gl.isContextLost()) {
      resetMirrorGL();
    }
    if (!ensureMirrorWindow()) return false;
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

  function noteOutputSize(w, h) {
    const changed = outputWidth !== w || outputHeight !== h;
    outputWidth = w;
    outputHeight = h;
    if (lastCORSBlocked || changed) {
      lastCORSBlocked = false;
      report(true);
    }
  }

  function blitElement(el, srcW, srcH) {
    if (!ensureMirrorWindow()) return false;
    const [targetW, targetH] = clampedDimensions(srcW, srcH);
    if (capturedSource && capturedSource !== el) {
      releaseCapture(capturedSource);
      capturedSource = null;
    }
    if (el.tagName === 'VIDEO') {
      capturedSource = el;
      const track = feedTrackFor(el);
      if (track) {
        showTrack(track);
        noteOutputSize(targetW, targetH);
        return true;
      }
    }
    // Whatever the feed shows is not this source's: hold it as a still if nothing can be drawn.
    if (!ensureMirrorGL()) {
      freezeFeed();
      return false;
    }
    if (mirrorCanvas.width !== targetW || mirrorCanvas.height !== targetH) {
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
      // Only now that the canvas holds this source's frame does the feed above it go.
      if (feedVideo || pendingFeed) hideFeed();
      noteOutputSize(drawW, drawH);
      return true;
    } catch (err) {
      freezeFeed();
      const isSecurity = err && (err.name === 'SecurityError' || String(err).includes('SecurityError'));
      if (isSecurity && el.tagName === 'VIDEO') requestCORSUpgrade(el);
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
    activeFrameWidth = 0;
    activeFrameHeight = 0;
    activeTiming = null;

    if (hasDecodableFrame(v)) {
      noteActiveFrameReady(v);
      blitElement(v, v.videoWidth, v.videoHeight);
    }
    armVideoFrameCallback(v);
  }

  // (Re)starts the per-frame blit chain for the active video. Also called when the active
  // video loads new media while held (see isHoldingFrame): it is never detached then, and a
  // pending callback is not guaranteed to survive the media reload.
  function armVideoFrameCallback(v) {
    if (!v.requestVideoFrameCallback) return;
    if (activeVideoCallbackId !== null && v.cancelVideoFrameCallback) {
      try { v.cancelVideoFrameCallback(activeVideoCallbackId); } catch (_) {}
    }
    const token = ++frameCallbackToken;
    const onFrame = () => {
      if (activeVideo !== v || sourceMode !== 'video' || token !== frameCallbackToken) return;
      if (rangeStart !== null) enforcePlaybackRange(v, false);
      if (hasDecodableFrame(v)) {
        noteActiveFrameReady(v);
        blitElement(v, v.videoWidth, v.videoHeight);
      }
      activeVideoCallbackId = v.requestVideoFrameCallback(onFrame);
    };
    activeVideoCallbackId = v.requestVideoFrameCallback(onFrame);
  }

  // The mirror may paint at up to 120 fps for fed videos (see VJDeckCEFTabController.mm); a
  // canvas page animating at a 120 Hz display's rate is still copied at most 60 times a second.
  const CANVAS_BLIT_INTERVAL_MS = 1000 / 60;
  let canvasBlitSlot = 0; // start of the 60 Hz slot the last canvas blit went in

  function ensureCanvasLoop() {
    if (rafId !== null) return;
    const step = (now) => {
      rafId = null;
      if (sourceMode === 'canvas') {
        // Per-frame blits reuse report()'s pick instead of re-walking the DOM every frame.
        if (!canvasTarget || !canvasTarget.isConnected) {
          const picked = pickCandidate();
          canvasTarget = picked.candidate ? picked.candidate.el : null;
        }
        // One blit per 60 Hz slot, on whatever display rate: slots advance by the interval,
        // with a millisecond of slack for timestamp jitter, and restart after a stall.
        if (canvasTarget && canvasTarget.width > 0 && canvasTarget.height > 0 &&
            now - canvasBlitSlot >= CANVAS_BLIT_INTERVAL_MS - 1) {
          const behind = now - canvasBlitSlot >= 2 * CANVAS_BLIT_INTERVAL_MS;
          canvasBlitSlot = behind ? now : canvasBlitSlot + CANVAS_BLIT_INTERVAL_MS;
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
