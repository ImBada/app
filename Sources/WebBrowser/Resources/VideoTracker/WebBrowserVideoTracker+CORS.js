  // Cross-origin videos: reloads an opaque <video> through VJDeck's CORS proxy so it can be drawn.

  // A cross-origin <video> loaded without `crossorigin` is opaque, so blitElement's texImage2D
  // throws SecurityError. VJDeck asks the native side to proxy that exact media URL with CORS
  // headers (most media CDNs omit them), and once it replies the element is reloaded with
  // crossOrigin="anonymous" at the same position and play state. Each URL is tried once per page.
  const corsRequestedURLs = new Set();
  const corsUpgradedVideos = new WeakMap(); // video -> media URL it was upgraded for
  // Tracks user/page pauses per media URL (ignoring pauses emitted by our own `v.load()`),
  // so a CORS reload triggered before `autoplay` starts at HAVE_ENOUGH_DATA does not cancel it.
  const explicitPausedURL = new WeakMap();
  const internalReloading = new WeakSet();

  function requestCORSUpgrade(v) {
    if (v.crossOrigin !== null || v.srcObject) return;
    const url = mediaURLWithoutHash(v);
    if (!/^https?:/i.test(url) || corsRequestedURLs.has(url)) return;
    corsRequestedURLs.add(url);
    try { console.debug('__VJDECK_CORS__:' + url); } catch (_) {}
  }

  // `state` carries the position and play state over from an earlier reload that failed.
  function reloadVideoKeepingState(v, crossOrigin, onFailure, state) {
    const time = state ? state.time : (Number.isFinite(v.currentTime) ? v.currentTime : 0);
    const neverPlayed = !v.played || v.played.length === 0;
    const pendingAutoplay = !!(
      v.autoplay && v.paused && !v.ended && time === 0 && neverPlayed
      && explicitPausedURL.get(v) !== mediaURLWithoutHash(v)
    );
    const wasPaused = state ? state.wasPaused : (v.paused && !pendingAutoplay);
    const rate = state ? state.rate : (Number(v.playbackRate) || 1.0);
    // With preload="none" a reloaded element fetches nothing and never reaches loadedmetadata,
    // so ask for metadata during the reload and give the page its own value back afterwards.
    const preloadAttr = v.getAttribute('preload');
    if (v.preload === 'none') v.preload = 'metadata';
    let settled = false;
    const cleanup = () => {
      v.removeEventListener('loadedmetadata', onReady);
      v.removeEventListener('error', onError, true);
      if (preloadAttr === null) {
        v.removeAttribute('preload');
      } else {
        v.setAttribute('preload', preloadAttr);
      }
    };
    const onReady = () => {
      if (settled) return;
      settled = true;
      cleanup();
      try { if (time > 0 && Number.isFinite(v.duration) && time < v.duration) v.currentTime = time; } catch (_) {}
      try { v.playbackRate = rate; } catch (_) {}
      if (wasPaused) {
        try { v.pause(); } catch (_) {}
      } else {
        const p = v.play();
        if (p && p.catch) p.catch(() => {});
      }
      if (activeVideo === v) {
        if (hasDecodableFrame(v)) {
          noteActiveFrameReady(v);
          blitElement(v, v.videoWidth, v.videoHeight);
        }
        armVideoFrameCallback(v);
      }
      report(true);
    };
    const fail = () => {
      if (settled) return;
      settled = true;
      cleanup();
      if (onFailure) onFailure({ wasPaused, time, rate });
    };
    // Capture phase also sees errors fired at <source> children, which do not bubble. Those fire
    // for every candidate the element skips, so only the last one failing (no source left) counts.
    const onError = (e) => {
      if (settled) return;
      if (e.target === v) {
        fail();
      } else if (e.target && e.target.tagName === 'SOURCE' && e.target.parentNode === v) {
        setTimeout(() => {
          if (v.networkState === HTMLMediaElement.NETWORK_NO_SOURCE && v.readyState === 0) fail();
        }, 0);
      }
    };
    v.addEventListener('loadedmetadata', onReady);
    v.addEventListener('error', onError, true);
    if (crossOrigin) {
      v.crossOrigin = crossOrigin;
    } else {
      v.removeAttribute('crossorigin');
    }
    internalReloading.add(v);
    try { v.load(); } finally { internalReloading.delete(v); }
    // load() pauses the element; resume now so playback (and loading) does not wait for metadata.
    if (!wasPaused) {
      const p = v.play();
      if (p && p.catch) p.catch(() => {});
    }
  }

  // The proxy must drop a URL before its element goes back to no-cors, or that reload would be
  // proxied too (without cookies) and fail the same way.
  const pendingRevokes = new Map(); // url -> callbacks waiting for the proxy to drop it
  function afterCORSRevoke(url, fn) {
    let waiting = pendingRevokes.get(url);
    if (!waiting) {
      waiting = [];
      pendingRevokes.set(url, waiting);
      try { console.debug('__VJDECK_CORS_REVOKE__:' + url); } catch (_) {}
      // Go ahead anyway if no reply comes (the tab is closing).
      setTimeout(() => window.__vjdeckCorsRevoked(url), 2000);
    }
    waiting.push(fn);
  }

  window.__vjdeckCorsRevoked = function(url) {
    const waiting = pendingRevokes.get(url);
    if (!waiting) return;
    pendingRevokes.delete(url);
    for (const fn of waiting) {
      try { fn(); } catch (_) {}
    }
  };

  window.__vjdeckCorsUpgradeReady = function(url) {
    const videos = [];
    collectElements(document, 'VIDEO', videos);
    for (const v of videos) {
      if (v.crossOrigin !== null || v.srcObject || mediaURLWithoutHash(v) !== url) continue;
      corsUpgradedVideos.set(v, url);
      reloadVideoKeepingState(v, 'anonymous', (state) => {
        // The proxied CORS load failed (e.g. the media needs cookies): restore the original
        // no-cors element so the page keeps playing; the Deck stays "CORS blocked".
        corsUpgradedVideos.delete(v);
        afterCORSRevoke(url, () => reloadVideoKeepingState(v, null, null, state));
      });
    }
  };

  // A page that later points an upgraded element at other media (SPA navigation) would load the
  // new URL in CORS mode without the proxy and fail. Put such an element back in no-cors mode;
  // if the new media is cross-origin too, the next blit requests an upgrade for it.
  // Checked on `error` as well, in case currentSrc was not updated yet when `loadstart` fired.
  const releaseRetargetedUpgrade = (e) => {
    const v = e.target;
    if (!v || v.tagName !== 'VIDEO' || !corsUpgradedVideos.has(v)) return;
    if (mediaURLWithoutHash(v) === corsUpgradedVideos.get(v)) return;
    corsUpgradedVideos.delete(v);
    explicitPausedURL.delete(v);
    if (v.crossOrigin === 'anonymous') {
      const shouldResume = !v.paused || !!v.autoplay;
      v.removeAttribute('crossorigin');
      internalReloading.add(v);
      try { v.load(); } finally { internalReloading.delete(v); }
      if (shouldResume) {
        const p = v.play();
        if (p && p.catch) p.catch(() => {});
      }
    }
  };
  document.addEventListener('loadstart', releaseRetargetedUpgrade, true);
  document.addEventListener('error', releaseRetargetedUpgrade, true);
