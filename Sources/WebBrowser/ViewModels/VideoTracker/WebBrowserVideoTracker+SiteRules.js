  // Site-specific rules: ad detection, live detection, and Bilibili's play-info for waveforms.

  // Ads. While an ad plays, Deck loop and the playback range leave the video alone, and the
  // source picker may hand output over to it.
  //
  // Ad videos, or containers that hold nothing but ads (`closest` also matches the video):
  // - Google IMA: its container, and the ad <video> it creates with title="Advertisement" when
  //   the page gives it no video element (Niconico's pre-roll, in unclassed divs).
  // - CHZZK: the pre-roll/mid-roll ad wrappers and the pzp player's ad layer. pzp's
  //   `pzp-pc--adbreak` state class does not belong here: it sits on the root that also holds the
  //   content video, so matching it would mark the content as an ad too.
  // - SOOP: the pre-roll ad <video> that plays beside the paused live player.
  const AD_CONTAINER_SELECTOR =
    '.ima-ad-container, .video-ads, [data-ad-playing="true"], video[title="Advertisement"], ' +
    '#preAdPlayerWrapper, #midAdPlayerWrapper, .webplayer-internal-core-ad-ui, ' +
    'video#da_video';
  // YouTube marks an ad with a class on its player root, or shows the ad overlay.
  const YOUTUBE_PLAYER_SELECTOR = '.html5-video-player, #movie_player';
  const YOUTUBE_AD_PLAYER_SELECTOR = '.html5-video-player.ad-showing, .html5-video-player.ad-interrupting';
  const YOUTUBE_AD_OVERLAY_SELECTOR =
    '.ytp-ad-player-overlay, .ytp-ad-player-overlay-layout, .ytp-ad-skip-button-modern, .ytp-skip-ad-button';

  function isShown(el) {
    return !!(el && (el.offsetWidth > 0 || el.offsetHeight > 0));
  }

  // The ad state of the player that holds `v`: true or false inside a known player, else null.
  function adStateOfOwnPlayer(v) {
    if (v.closest(AD_CONTAINER_SELECTOR)) return true;
    const ytPlayer = v.closest(YOUTUBE_PLAYER_SELECTOR);
    if (!ytPlayer) return null;
    if (ytPlayer.classList.contains('ad-showing') || ytPlayer.classList.contains('ad-interrupting')) {
      return true;
    }
    return isShown(ytPlayer.querySelector(YOUTUBE_AD_OVERLAY_SELECTOR));
  }

  // Source ranking: only the video's own player counts.
  function isAdElement(v) {
    try {
      if (!v || !v.closest) return false;
      return adStateOfOwnPlayer(v) === true;
    } catch (_) {}
    return false;
  }

  // Loop and range suspension: a video outside any known player also counts as an ad while a
  // YouTube ad shows anywhere on the page.
  function isAdPlaying(v) {
    try {
      if (v && v.closest) {
        const own = adStateOfOwnPlayer(v);
        if (own !== null) return own;
      }
      const doc = (v && v.ownerDocument) || document;
      if (doc.querySelector(YOUTUBE_AD_PLAYER_SELECTOR)) return true;
      return isShown(doc.querySelector(YOUTUBE_AD_OVERLAY_SELECTOR));
    } catch (_) {}
    return false;
  }

  // Live detection. Most live players report an infinite duration, but Niconico Live's MSE
  // player reports a finite duration that grows with the live edge, which would read as a short
  // VOD and keep restarting the waveform analysis. Its program pages carry the program status in
  // `#embedded-data`, rendered with the page: the program's MSE player is live while it says
  // ON_AIR. The status is read again at most every NICONICO_STATUS_RETRY_MS until it settles
  // (ON_AIR or ENDED), so a page opened in the waiting room is picked up once the broadcast
  // starts without parsing the props on every report. Props describing another program (the
  // address changed in-page after they rendered) are not trusted.
  const NICONICO_STATUS_RETRY_MS = 5000;
  let niconicoLiveCheckedURL = null;
  let niconicoLiveStatus = null;
  let niconicoLiveCheckedAt = 0;
  function isNiconicoLiveOnAir() {
    let href;
    let programID;
    try {
      if (location.hostname !== 'live.nicovideo.jp' || !location.pathname.startsWith('/watch/')) return false;
      href = location.href;
      programID = location.pathname.split('/')[2] || '';
    } catch (_) { return false; }
    const now = performance.now();
    if (href === niconicoLiveCheckedURL
        && (niconicoLiveStatus === 'ON_AIR' || niconicoLiveStatus === 'ENDED' || niconicoLiveStatus === 'OTHER_PROGRAM'
            || now - niconicoLiveCheckedAt < NICONICO_STATUS_RETRY_MS)) {
      return niconicoLiveStatus === 'ON_AIR';
    }
    let status = null;
    try {
      const props = document.getElementById('embedded-data')?.getAttribute('data-props');
      const program = props ? JSON.parse(props)?.program : null;
      if (program) {
        const propsID = program.nicoliveProgramId;
        status = (typeof propsID === 'string' && propsID !== programID)
          ? 'OTHER_PROGRAM'
          : (typeof program.status === 'string' ? program.status : null);
      }
    } catch (_) {}
    niconicoLiveCheckedURL = href;
    niconicoLiveStatus = status;
    niconicoLiveCheckedAt = now;
    return status === 'ON_AIR';
  }

  function isLiveVideo(v) {
    const d = v.duration;
    if (!Number.isFinite(d) || d <= 0 || d > 86400 * 7) return true;
    // Only the program's MSE player; a promo clip on the page keeps its own timeline.
    return mediaURLWithoutHash(v).startsWith('blob:') && isNiconicoLiveOnAir();
  }

  // Bilibili renders window.__playinfo__ (the DASH stream list) into the page for the video the
  // document loaded with; the native waveform reads its lowest-bitrate audio from it. SPA navigation
  // to another video leaves it describing the old video, so it is posted only while the address is
  // still the document's load URL, once per visit to that URL.
  const isBilibiliPage = (() => {
    try { return /(^|\.)bilibili\.com$/i.test(location.hostname); } catch (_) { return false; }
  })();
  const MAX_PLAYINFO_CHARS = 2 * 1024 * 1024;
  let playInfoLoadURL = null;
  let postedPlayInfo = null;

  function withoutHash(url) {
    const i = url.indexOf('#');
    return i < 0 ? url : url.slice(0, i);
  }

  function reportBilibiliPlayInfo() {
    if (!isBilibiliPage) return;
    try {
      if (playInfoLoadURL === null) {
        const nav = performance.getEntriesByType('navigation')[0];
        playInfoLoadURL = nav && typeof nav.name === 'string' ? withoutHash(nav.name) : '';
      }
      if (!playInfoLoadURL || withoutHash(location.href) !== playInfoLoadURL) {
        postedPlayInfo = null;
        return;
      }
      const info = window.__playinfo__;
      if (!info || typeof info !== 'object' || info === postedPlayInfo) return;
      postedPlayInfo = info;
      const json = JSON.stringify(info);
      if (typeof json !== 'string' || json.length > MAX_PLAYINFO_CHARS) return;
      console.debug('__VJDECK_MSG__:' + JSON.stringify({
        type: 'bilibiliPlayInfo',
        pageURL: location.href,
        json
      }));
    } catch (_) {}
  }

  // A page restored from the back/forward cache starts over on the native side.
  window.addEventListener('pageshow', (e) => {
    if (e && e.persisted) {
      postedPlayInfo = null;
      reportBilibiliPlayInfo();
    }
  });
