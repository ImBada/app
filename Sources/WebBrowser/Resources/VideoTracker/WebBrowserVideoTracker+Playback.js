  // Playback control from the Deck: transport, loop, playback range, cue, volume, mute and rate.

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

  function activeTargetVideo() {
    const list = getVideoCandidates();
    if (!list.length) return null;
    return list[preferredIndex(list)].el;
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

  window.__vjdeckSeek = function(seconds, serial) {
    // Echoed even when the seek cannot run, so VJDeck takes the time that comes instead of
    // holding at the target.
    if (Number.isFinite(serial)) lastSeekSerial = serial;
    const v = activeTargetVideo();
    if (v && Number.isFinite(v.duration) && v.duration > 0) {
      const target = Math.max(0, Math.min(v.duration, Number(seconds) || 0));
      try { v.currentTime = target; } catch (_) {}
    }
    report(true);
  };

  window.__vjdeckSetPlaying = function(playing) {
    const v = activeTargetVideo();
    if (!v) return;
    if (playing) {
      if (v.paused) {
        const p = v.play();
        if (p && p.catch) p.catch(() => {});
      }
    } else if (!v.paused) {
      v.pause();
    }
    setTimeout(() => report(true), 60);
  };

  function playbackRangeSeconds(v) {
    if (rangeStart === null || !v) return null;
    const d = v.duration;
    if (isLiveVideo(v)) return null;
    return { start: rangeStart * d, end: rangeEnd * d };
  }

  // Keeps the active video inside the Deck's playback range: playback from outside it (or from
  // its out point) starts at the in point, and reaching the out point loops or pauses there.
  // Ads keep their own timeline.
  function enforcePlaybackRange(v, starting) {
    if (v !== activeVideo || (v.paused && !starting)) return;
    const r = playbackRangeSeconds(v);
    if (!r) return;
    const t = v.currentTime;
    const atEnd = t >= r.end - 0.04;
    if (!atEnd && t >= r.start - 0.05) return;
    if (isAdPlaying(v)) return;
    if (starting || !atEnd || loopOverride) {
      try { v.currentTime = r.start; } catch (_) {}
    } else {
      try { v.pause(); } catch (_) {}
      try { v.currentTime = r.end; } catch (_) {}
      setTimeout(() => report(true), 0);
    }
  }

  window.__vjdeckSetPlaybackRange = function(start, end) {
    const s = Number(start);
    const e = Number(end);
    if (start === null || end === null || !Number.isFinite(s) || !Number.isFinite(e) || e <= s) {
      rangeStart = null;
      rangeEnd = null;
    } else {
      rangeStart = Math.max(0, Math.min(1, s));
      rangeEnd = Math.max(0, Math.min(1, e));
      const v = activeTargetVideo();
      if (v) enforcePlaybackRange(v, false);
    }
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
    const unmuting = clamped > 0.001;
    const target = unmuting ? activeTargetVideo() : null;
    if (unmuting) {
      forceMuteState = null;
    }
    const videos = [];
    collectElements(document, 'VIDEO', videos);
    for (const v of videos) {
      try {
        v.volume = clamped;
        if (unmuting && v === target && v.muted) {
          v.muted = false;
        }
      } catch (_) {}
    }
    try {
      document.querySelectorAll('audio').forEach(a => {
        a.volume = clamped;
        if (unmuting && a.muted) a.muted = false;
      });
    } catch (_) {}
    report(true);
  };

  // Tab-level mute is enforced by CEF (`SetAudioMuted`) without mutating DOM `.muted`, so
  // page-muted previews stay distinct and lifting tab mute never overrides page decisions.
  window.__vjdeckSetMuted = function(muted) {
    forceMuteState = muted ? true : null;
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
        if (evt === 'play') {
          notePlayStarted(v);
          explicitPausedURL.delete(v);
        }
        if (evt === 'pause') {
          seenPlaying.delete(v);
          if (!internalReloading.has(v)) explicitPausedURL.set(v, mediaURLWithoutHash(v));
        }
        if (evt === 'ended') seenPlaying.delete(v);
        if (v === activeVideo) {
          syncVideoLoop(v);
        }
        if (evt === 'play' && v === activeVideo && rangeStart !== null) {
          enforcePlaybackRange(v, true);
        }
        if (evt === 'ended' && loopOverride && v === activeVideo && !isAdPlaying(v)) {
          try {
            const range = playbackRangeSeconds(v);
            v.currentTime = range ? range.start : 0;
            const p = v.play();
            if (p && p.catch) p.catch(() => {});
          } catch (_) {}
        }
        if (v === activeVideo && v.readyState >= 2 && v.videoWidth > 0 && v.videoHeight > 0) {
          blitElement(v, v.videoWidth, v.videoHeight);
        }
        if (evt === 'loadeddata' && v === activeVideo) {
          armVideoFrameCallback(v);
        }
      }
      report(false);
    }, true);
  });

  // Backstop for the per-frame range check (e.g. no requestVideoFrameCallback).
  document.addEventListener('timeupdate', (e) => {
    if (rangeStart !== null && e.target && e.target === activeVideo) enforcePlaybackRange(e.target, false);
  }, true);
