  // Audio state for the tab's speaker icon.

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

  // Playing with sound on the page itself, ignoring CEF's tab-level mute.
  function mediaHasSound(m) {
    return !m.paused && !m.ended && !m.muted && m.volume > 0 && hasAudio(m);
  }

  // `audible`: sound is playing now. `audibleIfUnmuted`: sound would play if CEF's tab-level
  // mute were lifted, so unmuting can show the speaker right away without counting muted banners.
  function audioState() {
    let audibleIfUnmuted = false;
    const media = activeVideo ? [...seenMedia, activeVideo] : seenMedia;
    for (const m of media) {
      if (mediaHasSound(m)) {
        audibleIfUnmuted = true;
      } else if (!m.isConnected && (m.paused || m.ended)) {
        seenMedia.delete(m);
      }
    }
    for (const node of liveAudioSources) {
      const state = node.context ? node.context.state : 'closed';
      if (state === 'running') {
        audibleIfUnmuted = true;
      } else if (state === 'closed') {
        liveAudioSources.delete(node);
      }
    }
    return { audible: forceMuteState !== true && audibleIfUnmuted, audibleIfUnmuted };
  }
