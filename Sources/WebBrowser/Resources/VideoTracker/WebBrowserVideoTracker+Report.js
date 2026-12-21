  // Reports the picked source and its state to VJDeck, and lets VJDeck choose the source.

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
    // The exact time behind a video report whose time is read fresh, for the Deck and Auto Sync.
    let clockVideo = null;
    canvasTarget = (picked.candidate && sourceMode === 'canvas') ? picked.candidate.el : null;
    if (picked.candidate) rescanAfterSourceLoss = false;
    if (!picked.candidate) {
      // See SOURCE_LOSS_RESCAN_MS: `activeVideo` is still the video shown until now. Only the
      // periodic report clears the request once the window is over, so it walks once past it.
      const now = performance.now();
      if (activeVideo) activeVideoLostAt = now;
      if (now - activeVideoLostAt < SOURCE_LOSS_RESCAN_MS) rescanAfterSourceLoss = true;
      setExportTarget(null);
      noteExportAdvancing(false);
      detachVideoCallback();
      lastCORSBlocked = false;
      payload = { found: false, mode: sourceMode, count: 0, corsBlocked: false };
    } else {
      const c = picked.candidate;
      if (sourceMode === 'video') {
        const v = c.el;
        const adPlaying = isAdPlaying(v);
        syncVideoLoop(v, adPlaying);
        setExportTarget(v);
        noteExportAdvancing(c.playing && !v.seeking && v.readyState >= 3);
        attachVideoCallback(v);
        const src = mediaURLWithoutHash(v);
        let timing;
        if (c.holding && activeTiming && !(Number.isFinite(v.duration) && v.duration > 0)) {
          // A new source keeps the length until its own arrives, so the bar does not blink to
          // LIVE, but not the old source's time: it starts at its own.
          timing = activeTimingSrc === src ? activeTiming : {
            currentTime: Number.isFinite(v.currentTime) && v.currentTime >= 0 ? Math.round(v.currentTime * 10) / 10 : 0,
            duration: activeTiming.duration,
            isLive: activeTiming.isLive
          };
        } else {
          const dur = Number.isFinite(v.duration) && v.duration > 0 ? v.duration : 0;
          const isLive = isLiveVideo(v);
          timing = {
            currentTime: Number.isFinite(v.currentTime) && v.currentTime >= 0 ? Math.round(v.currentTime * 10) / 10 : 0,
            duration: isLive ? 0 : Math.round(dur * 10) / 10,
            isLive
          };
          // A held video that seeks has its exact time too: the seek target. Without it, a seek
          // the page makes into unbuffered media would leave VJDeck its time from before. One
          // held while its source loads may not have its position back yet. A held video with no
          // length repeats this time, which so stays the one its last exact time came with.
          if (!c.holding || v.seeking) {
            activeTiming = timing;
            activeTimingSrc = src;
            clockVideo = v;
          }
        }
        payload = {
          found: true,
          mode: 'video',
          // The video's own size (shown as Native). The engine export scales frames above 4K down
          // by itself (VJDeckCEFVideoExport).
          sourceWidth: c.width,
          sourceHeight: c.height,
          isPlaying: c.playing,
          isMuted: forceMuteState === true || !!v.muted || v.volume === 0,
          volume: typeof v.volume === 'number' ? Math.round(v.volume * 100) / 100 : 1.0,
          isLooping: !!loopOverride,
          playbackRate: Number(v.playbackRate) || 1.0,
          currentTime: timing.currentTime,
          duration: timing.duration,
          isLive: timing.isLive,
          isAdPlaying: adPlaying,
          count: picked.count,
          activeIndex: picked.index,
          activeSourceId: getSourceId(c.el),
          // The engine export reads the compositor's frames: cross-origin media is no obstacle.
          corsBlocked: false,
          mediaSrc: src,
          // Time moves (not paused, seeking or starved), so the exact time below can be extrapolated.
          clockAdvancing: c.playing && !v.seeking && v.readyState >= 3
        };
      } else {
        setExportTarget(null);
        noteExportAdvancing(false);
        detachVideoCallback();
        ensureCanvasLoop();
        const [targetW, targetH] = clampedDimensions(c.width, c.height);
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
          activeSourceId: getSourceId(c.el),
          corsBlocked: lastCORSBlocked,
          mediaSrc: ''
        };
      }
    }

    const audio = audioState();
    payload.audible = audio.audible;
    payload.audibleIfUnmuted = audio.audibleIfUnmuted;
    payload.editingText = isEditingText();
    const sig = JSON.stringify(payload);
    const nowMs = Date.now();
    const hasClock = !!clockVideo && Number.isFinite(clockVideo.currentTime) && clockVideo.currentTime >= 0;
    // While the time moves, exact times go out at least this often even if the rounded report is
    // unchanged (slow rates move the rounded time less often than VJDeck extrapolates).
    const clockDue = hasClock && payload.clockAdvancing && nowMs - lastClockSentMs >= 150;
    if (!force && sig === lastSignature && !clockDue) return;
    lastSignature = sig;
    let message = sig;
    // Left out of the signature: they change on every call. Date.now() lets VJDeck place the
    // sample regardless of delivery lag.
    if (hasClock) {
      payload.preciseTime = clockVideo.currentTime;
      // The report's length is rounded; the exact time is looped at the exact one.
      const exactDuration = clockVideo.duration;
      payload.preciseDuration = Number.isFinite(exactDuration) && exactDuration > 0 ? exactDuration : 0;
      // Held for a seek (a loop's among them), not paused or starved.
      payload.clockSeeking = !!clockVideo.seeking;
      payload.clockWallMs = nowMs;
      payload.seekSerial = lastSeekSerial;
      lastClockSentMs = nowMs;
      message = JSON.stringify(payload);
    }
    try {
      console.debug('__VJDECK_MSG__:' + message);
    } catch (_) {}
  }

  window.__vjdeckSetSourceMode = function(mode) {
    const next = (mode === 'canvas') ? 'canvas' : 'video';
    if (sourceMode !== next) {
      sourceMode = next;
      pinnedElement = null;
      lastCORSBlocked = false;
      detachVideoCallback();
      // The mirror draws canvases only; a video comes through the engine export.
      if (next === 'video') {
        canvasTarget = null;
        closeMirrorOnly();
      }
    }
    updateFocusHold();
    report(true);
  };

  window.__vjdeckForceReport = function() {
    invalidateCandidateCache();
    const picked = pickCandidate();
    if (picked.candidate && sourceMode === 'canvas') {
      blitElement(picked.candidate.el, picked.candidate.width, picked.candidate.height);
    }
    report(true);
    if (exportTarget) sendExportReport(true);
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

  window.__vjdeckSelectSource = function(sourceId) {
    const list = sourceMode === 'canvas' ? getCanvasCandidates() : getVideoCandidates();
    if (!list.length) return;
    const match = list.find(c => getSourceId(c.el) === sourceId);
    if (!match) {
      // The clicked source vanished before selection: refresh the picker instead of switching
      // the live Deck to a different element that moved into the old index.
      if (previewActive) renderPreviewAtlasFrame(true);
      return;
    }
    pinnedElement = match.el;
    lastCORSBlocked = false;
    if (sourceMode === 'canvas') {
      canvasTarget = match.el;
      if (match.el.width > 0 && match.el.height > 0) {
        blitElement(match.el, match.el.width, match.el.height);
      }
    }
    report(true);
  };
