  // Output: draws the picked source onto a WebGL2 canvas in a hidden `__vjdeck_mirror` popup, which
  // CEF renders off-screen and hands to VJDeck as IOSurface frames, once per video frame.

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
    closePreviewAtlasWindow();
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
