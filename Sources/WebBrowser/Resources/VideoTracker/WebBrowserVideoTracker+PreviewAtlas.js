  // Source picker previews: draws every candidate into one atlas canvas in a hidden
  // `__vjdeck_preview_atlas` popup while VJDeck's source picker is open.

  const ATLAS_TILE_W = 264;
  const ATLAS_TILE_H = 148;
  const MAX_SOURCE_SNAPSHOTS = 16;

  let previewActive = false;
  let previewWin = null;
  let previewCanvas = null;
  let previewGL = null;
  let previewProgram = null;
  let previewTexture = null;
  let previewMaxTexSize = 4096;
  let previewRafId = null;
  let previewLastDrawAt = 0;
  let previewLastSignature = '';
  // Preserves card order while the hover picker stays open so pausing/playing a video never
  // shuffles tiles under the cursor or desynchronizes card IDs from atlas paints.
  let previewOrderIds = [];

  function resetPreviewAtlasGL() {
    if (previewCanvas && previewCanvas.parentNode) {
      try { previewCanvas.parentNode.removeChild(previewCanvas); } catch (_) {}
    }
    previewCanvas = null;
    previewGL = null;
    previewProgram = null;
    previewTexture = null;
  }

  function closePreviewAtlasWindow() {
    previewActive = false;
    if (previewRafId !== null && window.cancelAnimationFrame) {
      try { window.cancelAnimationFrame(previewRafId); } catch (_) {}
    }
    previewRafId = null;
    previewLastSignature = '';
    previewOrderIds = [];
    resetPreviewAtlasGL();
    if (previewWin && !previewWin.closed) {
      try { previewWin.close(); } catch (_) {}
    }
    previewWin = null;
  }

  function ensurePreviewAtlasGL() {
    if (previewGL && previewGL.isContextLost && previewGL.isContextLost()) {
      resetPreviewAtlasGL();
    }
    if (previewWin && previewWin.closed) {
      previewWin = null;
      resetPreviewAtlasGL();
    }
    if (!previewWin) {
      try {
        previewWin = window.open('about:blank', '__vjdeck_preview_atlas');
      } catch (_) {
        previewWin = null;
      }
      if (!previewWin || !previewWin.document) {
        previewWin = null;
        return false;
      }
      try {
        const pdoc = previewWin.document;
        pdoc.documentElement.style.cssText = 'margin:0;padding:0;width:100%;height:100%;overflow:hidden;background:#000;';
        pdoc.body.style.cssText = 'margin:0;padding:0;width:100%;height:100%;overflow:hidden;background:#000;';
      } catch (_) {}
    }
    if (!previewCanvas) {
      const pdoc = previewWin.document;
      previewCanvas = pdoc.createElement('canvas');
      previewCanvas.id = PREVIEW_ATLAS_ID;
      previewCanvas.width = ATLAS_TILE_W * 2;
      previewCanvas.height = ATLAS_TILE_H;
      previewCanvas.style.cssText = 'position:fixed;inset:0;width:100vw;height:100vh;display:block;';
      previewCanvas.addEventListener('webglcontextlost', (e) => {
        e.preventDefault();
        previewGL = null;
        previewProgram = null;
        previewTexture = null;
      }, false);
      pdoc.body.appendChild(previewCanvas);
    }
    if (previewGL) return true;

    previewGL = previewCanvas.getContext('webgl2', {
      alpha: false,
      antialias: false,
      depth: false,
      stencil: false,
      preserveDrawingBuffer: false,
      powerPreference: 'high-performance'
    });
    if (!previewGL) return false;

    const vs = previewGL.createShader(previewGL.VERTEX_SHADER);
    previewGL.shaderSource(vs, `#version 300 es
      out vec2 uv;
      void main() {
        vec2 p = vec2((gl_VertexID & 1) * 2 - 1, (gl_VertexID >> 1) * 2 - 1);
        uv = vec2(p.x * 0.5 + 0.5, 1.0 - (p.y * 0.5 + 0.5));
        gl_Position = vec4(p, 0.0, 1.0);
      }`);
    previewGL.compileShader(vs);
    if (previewGL.getShaderParameter && !previewGL.getShaderParameter(vs, previewGL.COMPILE_STATUS)) {
      resetPreviewAtlasGL();
      return false;
    }

    const fs = previewGL.createShader(previewGL.FRAGMENT_SHADER);
    previewGL.shaderSource(fs, `#version 300 es
      precision mediump float;
      uniform sampler2D uTex;
      in vec2 uv;
      out vec4 col;
      void main() {
        col = texture(uTex, uv);
      }`);
    previewGL.compileShader(fs);
    if (previewGL.getShaderParameter && !previewGL.getShaderParameter(fs, previewGL.COMPILE_STATUS)) {
      resetPreviewAtlasGL();
      return false;
    }

    previewProgram = previewGL.createProgram();
    previewGL.attachShader(previewProgram, vs);
    previewGL.attachShader(previewProgram, fs);
    previewGL.linkProgram(previewProgram);
    if (previewGL.getProgramParameter && !previewGL.getProgramParameter(previewProgram, previewGL.LINK_STATUS)) {
      resetPreviewAtlasGL();
      return false;
    }

    if (previewGL.getParameter && previewGL.MAX_TEXTURE_SIZE !== undefined) {
      const limit = previewGL.getParameter(previewGL.MAX_TEXTURE_SIZE);
      if (typeof limit === 'number' && limit >= 64) previewMaxTexSize = limit;
    }

    previewTexture = previewGL.createTexture();
    previewGL.bindTexture(previewGL.TEXTURE_2D, previewTexture);
    previewGL.texParameteri(previewGL.TEXTURE_2D, previewGL.TEXTURE_MIN_FILTER, previewGL.LINEAR);
    previewGL.texParameteri(previewGL.TEXTURE_2D, previewGL.TEXTURE_MAG_FILTER, previewGL.LINEAR);
    previewGL.texParameteri(previewGL.TEXTURE_2D, previewGL.TEXTURE_WRAP_S, previewGL.CLAMP_TO_EDGE);
    previewGL.texParameteri(previewGL.TEXTURE_2D, previewGL.TEXTURE_WRAP_T, previewGL.CLAMP_TO_EDGE);
    previewGL.pixelStorei(previewGL.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
    return true;
  }

  function previewAtlasGrid(count) {
    const n = Math.max(1, Math.min(count, MAX_SOURCE_SNAPSHOTS));
    let cols;
    if (n <= 4) cols = n;
    else if (n <= 6) cols = 3;
    else cols = 4;
    const rows = Math.max(1, Math.ceil(n / cols));
    return { cols, rows, count: Math.min(count, MAX_SOURCE_SNAPSHOTS) };
  }

  // Orders candidates stably across an open preview session and guarantees the active source is
  // never omitted when total candidates exceed MAX_SOURCE_SNAPSHOTS.
  function selectPreviewEntries(list, activeIdx) {
    const entries = list.map((candidate, rankIndex) => ({
      id: getSourceId(candidate.el),
      rankIndex,
      candidate,
      isActive: rankIndex === activeIdx
    }));
    let ordered;
    if (!previewOrderIds.length) {
      ordered = entries;
    } else {
      const byId = new Map(entries.map(e => [e.id, e]));
      ordered = [];
      for (const id of previewOrderIds) {
        const found = byId.get(id);
        if (found) {
          ordered.push(found);
          byId.delete(id);
        }
      }
      for (const remaining of byId.values()) ordered.push(remaining);
    }
    previewOrderIds = ordered.map(e => e.id);
    if (ordered.length <= MAX_SOURCE_SNAPSHOTS) return ordered;
    const capped = ordered.slice(0, MAX_SOURCE_SNAPSHOTS);
    const activeEntry = ordered.find(e => e.isActive);
    if (activeEntry && !capped.some(e => e.id === activeEntry.id)) {
      capped[MAX_SOURCE_SNAPSHOTS - 1] = activeEntry;
    }
    return capped;
  }

  function renderPreviewAtlasFrame(forceReport) {
    if (!previewActive) return;
    if (forceReport) invalidateCandidateCache();
    const list = sourceMode === 'canvas' ? getCanvasCandidates() : getVideoCandidates();
    const activeIdx = list.length ? preferredIndex(list) : 0;
    const selected = selectPreviewEntries(list, activeIdx);
    const grid = previewAtlasGrid(selected.length);
    const atlasW = grid.cols * ATLAS_TILE_W;
    const atlasH = grid.rows * ATLAS_TILE_H;
    const glReady = grid.count > 0 && ensurePreviewAtlasGL();
    if (glReady) {
      if (previewCanvas.width !== atlasW || previewCanvas.height !== atlasH) {
        previewCanvas.width = atlasW;
        previewCanvas.height = atlasH;
      }
      const drawBufW = previewGL.drawingBufferWidth || atlasW;
      const drawBufH = previewGL.drawingBufferHeight || atlasH;
      previewGL.viewport(0, 0, drawBufW, drawBufH);
      if (previewGL.clearColor && previewGL.clear) {
        previewGL.clearColor(0, 0, 0, 1);
        previewGL.clear(previewGL.COLOR_BUFFER_BIT);
      }
      previewGL.useProgram(previewProgram);
      previewGL.bindTexture(previewGL.TEXTURE_2D, previewTexture);
    }

    const items = [];
    for (let i = 0; i < grid.count; i++) {
      const entry = selected[i];
      const c = entry.candidate;
      const el = c.el;
      let hasFrame = false;
      let corsBlocked = false;

      const canBlit = glReady && el && c.width >= 2 && c.height >= 2
        && c.width <= previewMaxTexSize && c.height <= previewMaxTexSize
        && !c.holding
        && (el.tagName !== 'VIDEO' || hasDecodableFrame(el));
      if (canBlit) {
        const col = i % grid.cols;
        const row = Math.floor(i / grid.cols);
        const tileW = (previewGL.drawingBufferWidth || atlasW) / grid.cols;
        const tileH = (previewGL.drawingBufferHeight || atlasH) / grid.rows;
        const tileX = col * tileW;
        // WebGL viewport Y=0 is bottom; place row 0 at top to match Metal top-left UVs.
        const tileY = (grid.rows - 1 - row) * tileH;
        const srcAspect = c.width / c.height;
        const tileAspect = tileW / tileH;
        let drawW = tileW;
        let drawH = tileH;
        if (srcAspect > tileAspect) {
          drawH = tileW / srcAspect;
        } else {
          drawW = tileH * srcAspect;
        }
        const drawX = Math.round(tileX + (tileW - drawW) * 0.5);
        const drawY = Math.round(tileY + (tileH - drawH) * 0.5);
        try {
          // Drain any prior GL error so we can detect non-throwing texImage2D failures and
          // avoid drawing the previous tile's pixels into this slot.
          if (previewGL.getError && previewGL.NO_ERROR !== undefined) {
            for (let g = 0; g < 8 && previewGL.getError() !== previewGL.NO_ERROR; g++) {}
          }
          previewGL.viewport(drawX, drawY, Math.max(2, Math.round(drawW)), Math.max(2, Math.round(drawH)));
          previewGL.texImage2D(previewGL.TEXTURE_2D, 0, previewGL.RGBA, previewGL.RGBA, previewGL.UNSIGNED_BYTE, el);
          const uploadErr = (previewGL.getError && previewGL.NO_ERROR !== undefined)
            ? previewGL.getError() : 0;
          if (uploadErr === 0) {
            previewGL.drawArrays(previewGL.TRIANGLE_STRIP, 0, 4);
            hasFrame = true;
          }
        } catch (err) {
          const isSecurity = !!(err && (err.name === 'SecurityError' || String(err).includes('SecurityError')));
          if (isSecurity) corsBlocked = true;
        }
      }

      let currentTime = 0;
      let duration = 0;
      let isLive = true;
      let isMuted = false;
      let isAudible = false;
      let isPiP = false;
      if (sourceMode === 'video') {
        const dur = Number.isFinite(el.duration) && el.duration > 0 ? el.duration : 0;
        isLive = isLiveVideo(el);
        currentTime = Number.isFinite(el.currentTime) && el.currentTime >= 0
          ? Math.round(el.currentTime * 10) / 10 : 0;
        duration = isLive ? 0 : Math.round(dur * 10) / 10;
        isMuted = forceMuteState === true || !!el.muted || el.volume === 0;
        isAudible = !!c.audible;
        isPiP = !!c.inPiP;
      }
      items.push({
        id: entry.id,
        index: entry.rankIndex,
        tileIndex: i,
        mode: sourceMode,
        width: c.width,
        height: c.height,
        isActive: entry.isActive,
        isPlaying: !!c.playing,
        isMuted,
        isAudible,
        isPiP,
        currentTime,
        duration,
        isLive,
        // The active tile shows the Deck's texture (SourcePreviewRenderHub): an active video comes
        // through the engine export, which CORS does not block, an active canvas through the mirror.
        // Other tiles only have the atlas.
        corsBlocked: entry.isActive
          ? sourceMode === 'canvas' && (corsBlocked || lastCORSBlocked)
          : corsBlocked,
        hasFrame
      });
    }

    const payload = {
      type: 'sourceSnapshots',
      mode: sourceMode,
      count: list.length,
      activeIndex: activeIdx,
      atlasCols: grid.cols,
      atlasRows: grid.rows,
      atlasWidth: atlasW,
      atlasHeight: atlasH,
      items
    };
    // Ignore rapidly changing currentTime when deduplicating metadata reports.
    const sig = JSON.stringify({
      mode: payload.mode,
      count: payload.count,
      activeIndex: payload.activeIndex,
      atlasCols: payload.atlasCols,
      atlasRows: payload.atlasRows,
      items: items.map(it => [it.id, it.index, it.tileIndex, it.width, it.height, it.isActive, it.isPlaying, it.isAudible, it.isPiP, it.duration, it.isLive, it.corsBlocked, it.hasFrame])
    });
    if (!forceReport && sig === previewLastSignature) return;
    previewLastSignature = sig;
    try {
      console.debug('__VJDECK_MSG__:' + JSON.stringify(payload));
    } catch (_) {}
  }

  function schedulePreviewAtlasLoop() {
    if (!previewActive || previewRafId !== null) return;
    const step = () => {
      previewRafId = null;
      if (!previewActive) return;
      const now = performance.now();
      if (now - previewLastDrawAt >= 32) {
        previewLastDrawAt = now;
        renderPreviewAtlasFrame(false);
      }
      previewRafId = window.requestAnimationFrame(step);
    };
    previewRafId = window.requestAnimationFrame(step);
  }

  window.__vjdeckStartPreviewAtlas = function() {
    previewActive = true;
    previewOrderIds = [];
    previewLastSignature = '';
    previewLastDrawAt = performance.now();
    renderPreviewAtlasFrame(true);
    schedulePreviewAtlasLoop();
  };

  window.__vjdeckStopPreviewAtlas = function() {
    closePreviewAtlasWindow();
  };

  window.__vjdeckCaptureSourceSnapshots = function() {
    if (!previewActive) return;
    renderPreviewAtlasFrame(true);
  };
