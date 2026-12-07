  // Window focus: reports focus moves, and holds back the window's blur from canvas pages that feed a
  // Deck.

  // Focus moves report right away; activeElement settles after focusout and blur.
  const reportFocusChange = () => setTimeout(() => report(false), 0);
  document.addEventListener('focusin', reportFocusChange, true);
  document.addEventListener('focusout', reportFocusChange, true);
  window.addEventListener('focus', reportFocusChange);
  window.addEventListener('blur', reportFocusChange);

  // Some canvas pages stop drawing when the window loses focus (Shadertoy calls Stop() from
  // window.onblur). While this tab's canvas feeds a Deck, the VJ is clicking the Deck window or
  // other apps, so the window's blur is held back from the page until the output ends; the page
  // then gets the blur it missed. Only the window's own focus events are touched: the page still
  // sees focus moving between its elements, and document.hasFocus() is unchanged. Blur listeners
  // the page added with addEventListener before this script ran still get the blur (and get it
  // again when the hold ends).
  let deckOutputActive = false;
  let holdingFocus = false;
  // The page has been told the window is focused although it is not.
  let blurWithheld = false;

  // Whether a Deck shows this tab (see updateFocusHold).
  window.__vjdeckSetDeckOutput = function(active) {
    deckOutputActive = !!active;
    updateFocusHold();
  };

  function dispatchWindowFocusEvent(type) {
    let evt = null;
    try {
      evt = new FocusEvent(type);
    } catch (_) {
      try { evt = new Event(type); } catch (_) { return; }
    }
    try { window.dispatchEvent(evt); } catch (_) {}
  }

  function updateFocusHold() {
    const next = deckOutputActive && sourceMode === 'canvas';
    if (next === holdingFocus) return;
    holdingFocus = next;
    if (next) {
      // The page may have stopped on an earlier blur: tell it the window is focused again.
      if (!document.hasFocus()) {
        blurWithheld = true;
        dispatchWindowFocusEvent('focus');
      }
    } else if (blurWithheld) {
      blurWithheld = false;
      if (!document.hasFocus()) dispatchWindowFocusEvent('blur');
    }
  }

  // Only the browser's own blur is held back; blur dispatched from script (the page's, or the
  // tracker's own at the end of a hold) passes through.
  function withholdsBlur(e) {
    if (!holdingFocus || !e || !e.isTrusted || e.target !== window) return false;
    blurWithheld = true;
    reportFocusChange();
    return true;
  }

  // Chromium runs a window's listeners in the order they were added, capture or not, and this
  // script runs after the page's own scripts, so no listener of ours gets ahead of a page's
  // window.onblur. Its handler slot is taken over instead: the page's handler, now or set later,
  // is called through a check, and reading window.onblur still returns the page's own function.
  // The slot is held only while the page has a handler, so clearing and setting onblur moves it
  // to the end of the listener list as it would without the tracker.
  (function guardWindowOnBlur() {
    try {
      let desc = null;
      for (let o = window; o && !desc; o = Object.getPrototypeOf(o)) {
        desc = Object.getOwnPropertyDescriptor(o, 'onblur');
      }
      if (!desc || !desc.get || !desc.set || !desc.configurable) return;
      let pageHandler = null;
      let slotHeld = false;
      const guard = function(e) {
        if (withholdsBlur(e)) return undefined;
        return typeof pageHandler === 'function' ? Reflect.apply(pageHandler, this, [e]) : undefined;
      };
      const setPageHandler = (v) => {
        pageHandler = (typeof v === 'function') ? v : null;
        const hold = pageHandler !== null;
        if (hold !== slotHeld) {
          desc.set.call(window, hold ? guard : null);
          slotHeld = hold;
        }
      };
      setPageHandler(desc.get.call(window));
      Object.defineProperty(window, 'onblur', {
        configurable: true,
        enumerable: desc.enumerable,
        get() { return pageHandler; },
        set(v) { setPageHandler(v); }
      });
    } catch (_) {}
  })();
  // Blur listeners the page adds from now on run after this one, which stops them.
  window.addEventListener('blur', (e) => {
    if (withholdsBlur(e)) e.stopImmediatePropagation();
  });
  // Only a real return of focus settles a withheld blur; a focus event the page dispatches does not.
  window.addEventListener('focus', (e) => {
    if (e.isTrusted && e.target === window) blurWithheld = false;
  });
