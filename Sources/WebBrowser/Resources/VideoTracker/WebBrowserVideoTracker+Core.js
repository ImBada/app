  // Shared state and source selection: finds the page's <video> (or <canvas>) elements, including
  // those in shadow roots and same-origin frames, and ranks them to pick the one a Deck shows.

  if (window.__vjdeckTrackerInstalled) return;
  window.__vjdeckTrackerInstalled = true;

  const MIRROR_ID = '__vjdeck_gpu_mirror';
  const MAX_W = 3840;
  const MAX_H = 2160;

  let sourceMode = 'video'; // 'video' | 'canvas'
  let pinnedElement = null;
  let canvasTarget = null; // canvas the per-frame loop blits; re-picked by report()
  let activeVideo = null;
  let activeVideoCallbackId = null;
  // Size and time of the active video's last decodable frame, so it can stay the source
  // while it seeks or reloads (see isHoldingFrame).
  let activeFrameWidth = 0;
  let activeFrameHeight = 0;
  let activeLastReadyAt = 0;
  // Timing last reported for the active video while it had a frame, reported again while a
  // held reload has no metadata, so the playback bar does not blink to LIVE / 0:00. Its time only
  // for the source it came from: a new source starts at its own.
  let activeTiming = null;
  let activeTimingSrc = '';
  // Bumped whenever the active video's frame-callback chain is (re)armed; older chains stop.
  let frameCallbackToken = 0;
  let rafId = null;
  let forceMuteState = null;
  let loopOverride = true;
  // Tracks when each <video> most recently entered playback so a newly started foreground
  // audible player can take over from an older unpinned audible corner player.
  const seenPlaying = new WeakSet();
  const playStartedOrder = new WeakMap();
  let nextPlayOrder = 0;
  function notePlayStarted(v) {
    if (!v || v.tagName !== 'VIDEO') return;
    seenPlaying.add(v);
    playStartedOrder.set(v, ++nextPlayOrder);
  }
  // Deck playback range, normalized to the active video's duration (null: whole video).
  let rangeStart = null;
  let rangeEnd = null;
  let lastSignature = '';
  // The serial of VJDeck's latest seek, echoed with exact times so a report sent before the seek
  // is not mistaken for one after it; and when the last exact time went out.
  let lastSeekSerial = 0;
  let lastClockSentMs = 0;
  // Whether the mirror could not draw the picked canvas (tainted by cross-origin content).
  let lastCORSBlocked = false;
  // Engine video export (VJDeck's CEF build): VJDeck reads the active video's frames straight from
  // the compositor through `window.__vjdeckExportTarget`; the token changes with the element or its
  // media.
  let exportTarget = null;
  let exportToken = 0;
  // Whether `exportTarget`'s playback time moves (playing, not seeking or starved), as last told
  // to VJDeck: an export that stops delivering frames meanwhile is stalled.
  let exportAdvancing = false;

  const PREVIEW_ATLAS_ID = '__vjdeck_gpu_preview_atlas';
  let nextSourceId = 1;
  const sourceIds = new WeakMap();

  function getSourceId(el) {
    let id = sourceIds.get(el);
    if (!id) {
      id = nextSourceId++;
      sourceIds.set(el, id);
    }
    return id;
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
        if (el.id !== MIRROR_ID && el.id !== PREVIEW_ATLAS_ID) out.push(el);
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
  // (shadow-root and iframe changes are not observed), or as soon as a cached element is gone.
  const CANDIDATE_REFRESH_MIN_MS = 400;
  const CANDIDATE_REFRESH_MAX_MS = 1500;
  // For this long after the active video went away, while reports find no source (report() sets
  // `rescanAfterSourceLoss`), every periodic report walks the DOM again (Start.js), and the first
  // one past the window once more: a page that
  // swaps its video for a new element is found as soon as that has a frame. Without it, a swap
  // inside a same-origin iframe (whose changes and media events never reach this document) waited
  // for the 1.5 s refresh while Decks went black. Only the 180 ms periodic report: reports from
  // media events keep the cache, so a burst of them (e.g. a volume change on every element) does
  // not walk per event, and one between two periodic reports does not delay the next walk.
  const SOURCE_LOSS_RESCAN_MS = 3000;
  let activeVideoLostAt = -Infinity;
  let rescanAfterSourceLoss = false;

  // Whether an element is still part of a live page. A same-origin iframe that loads a new document
  // leaves the old document's elements connected to it, but the document has no window any more.
  function isLiveElement(el) {
    if (!el.isConnected) return false;
    const doc = el.ownerDocument;
    return !doc || !!doc.defaultView;
  }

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
        || cached.elements.some(el => !isLiveElement(el));
      if (!stale) return cached.elements;
    }
    const elements = [];
    collectElements(document, tagName, elements);
    candidateCache[tagName] = { elements, time: now, generation: domGeneration };
    return elements;
  }

  function hasDecodableFrame(v) {
    return v.readyState >= 2 && v.videoWidth >= 16 && v.videoHeight >= 16;
  }

  // A video without a current frame is normally skipped. The active video drops to that
  // state while it seeks into an unbuffered range or reloads its source; skipping it then
  // would switch the Deck to another video's still frame, or to black when it is the only
  // video. Instead it stays the export target and the Deck holds its last frame until a new
  // one decodes. A source that is not actively fetching (emptied, or suspended at metadata, e.g.
  // a paused video given new media) is held only briefly, for players that clear src before
  // setting the next one; otherwise another playing video could never take over.
  const HOLD_IDLE_SOURCE_MS = 3000;
  function isHoldingFrame(v) {
    if (v !== activeVideo || !isLiveElement(v) || activeFrameWidth < 16 || activeFrameHeight < 16) return false;
    if (v.seeking) return true;
    const loading = !!v.currentSrc && !v.error && v.networkState === HTMLMediaElement.NETWORK_LOADING;
    return loading || performance.now() - activeLastReadyAt < HOLD_IDLE_SOURCE_MS;
  }

  function noteActiveFrameReady(v) {
    activeFrameWidth = v.videoWidth;
    activeFrameHeight = v.videoHeight;
    activeLastReadyAt = performance.now();
  }

  // Whether the page itself treats this video as audible (as opposed to a muted autoplay
  // hero banner or hover preview). Tab-level mute is enforced by CEF outside the DOM, so
  // `v.muted` always reflects the page's own mute state.
  function isAudibleCandidate(v) {
    if (typeof v.volume === 'number' && v.volume <= 0) return false;
    return !v.muted;
  }

  function isInPictureInPicture(v) {
    if (!v) return false;
    const root = (typeof v.getRootNode === 'function') ? v.getRootNode() : v.ownerDocument;
    return !!(root && root.pictureInPictureElement === v);
  }

  function isVisibleVideo(v, layoutArea) {
    if (layoutArea <= 0) return false;
    try {
      const win = (v.ownerDocument && v.ownerDocument.defaultView) || window;
      if (win && typeof win.getComputedStyle === 'function') {
        const style = win.getComputedStyle(v);
        if (style) {
          if (style.display === 'none' || style.visibility === 'hidden' || style.visibility === 'collapse') {
            return false;
          }
          if (parseFloat(style.opacity) === 0) return false;
        }
      }
    } catch (_) {}
    return true;
  }

  function getVideoCandidates() {
    const raw = collectCached('VIDEO');
    const candidates = [];
    for (const v of raw) {
      let vw = v.videoWidth || 0;
      let vh = v.videoHeight || 0;
      let holding = false;
      if (hasDecodableFrame(v)) {
        if (v === activeVideo) noteActiveFrameReady(v);
      } else if (isHoldingFrame(v)) {
        holding = true;
        if (vw < 16 || vh < 16) {
          vw = activeFrameWidth;
          vh = activeFrameHeight;
        }
      } else {
        continue;
      }
      const rect = v.getBoundingClientRect();
      const playing = !v.paused && !v.ended;
      if (playing) {
        if (!seenPlaying.has(v)) notePlayStarted(v);
      } else {
        seenPlaying.delete(v);
      }
      const audible = isAudibleCandidate(v);
      const inPiP = isInPictureInPicture(v);
      const isAd = isAdElement(v);
      const pixels = vw * vh;
      const layoutArea = Math.max(0, rect.width) * Math.max(0, rect.height);
      const visible = isVisibleVideo(v, layoutArea);
      const playOrder = playStartedOrder.get(v) || 0;
      candidates.push({ el: v, width: vw, height: vh, playing, audible, inPiP, visible, isAd, playOrder, pixels, layoutArea, holding });
    }
    candidates.sort((a, b) => {
      if (a.playing !== b.playing) return a.playing ? -1 : 1;
      if (a.inPiP !== b.inPiP) return a.inPiP ? -1 : 1;
      if (a.visible !== b.visible) return a.visible ? -1 : 1;
      if (a.audible !== b.audible) return a.audible ? -1 : 1;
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

  // The pinned element if listed, else the active video while it is holding its last frame or
  // still playing (so shrinking into an in-page miniplayer/PiP never loses output to a larger
  // homepage banner or preview of equal/lower priority), else the best-ranked candidate.
  function preferredIndex(list) {
    if (pinnedElement) {
      const idx = list.findIndex(c => c.el === pinnedElement);
      if (idx >= 0) return idx;
    }
    if (activeVideo) {
      const idx = list.findIndex(c => c.el === activeVideo);
      if (idx >= 0) {
        const active = list[idx];
        const best = list[0];
        if (active.holding) return idx;
        const activeVisibleOrPiP = active.inPiP || active.visible;
        if (active.playing && activeVisibleOrPiP) {
          const bestOutranksTier =
            (best.inPiP && !active.inPiP) ||
            (best.playing && best.visible && best.audible && !active.audible) ||
            (best.playing && best.visible && best.audible && active.audible &&
              best.el !== active.el && best.playOrder > active.playOrder);
          if (!bestOutranksTier) return idx;
        }
        // Pausing the active video (Deck Pause/CUE or in-page pause) must not hand output
        // over to a muted background autoplay video, even when the active video is site-muted
        // or at zero volume. Natural end (`ended`) and a recognized ad that is playing still hand
        // over; an ad video left paused on the page after its break does not.
        if (active.el.paused && !active.el.ended && activeVisibleOrPiP) {
          if (!best.audible && !best.inPiP && !(best.isAd && best.playing)) return idx;
        }
      }
    }
    return 0;
  }

  function pickCandidate() {
    const list = sourceMode === 'canvas' ? getCanvasCandidates() : getVideoCandidates();
    if (!list.length) {
      pinnedElement = null;
      return { candidate: null, count: 0, index: 0 };
    }
    if (pinnedElement && !list.some(c => c.el === pinnedElement)) {
      pinnedElement = null;
    }
    const idx = preferredIndex(list);
    return { candidate: list[idx], count: list.length, index: idx };
  }

  function mediaURLWithoutHash(v) {
    const src = (v && v.currentSrc) || '';
    const hash = src.indexOf('#');
    return hash >= 0 ? src.slice(0, hash) : src;
  }
