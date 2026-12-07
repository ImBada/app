import CoreVideo
import IOSurface
import JavaScriptCore
import XCTest

extension WebBrowserDeckTests {
    // MARK: - Canvas Output Focus Hold

    /// Pages like Shadertoy stop drawing on window blur; while their canvas feeds a Deck the page
    /// must not see the window lose focus, and must get the missed blur once the output ends.
    func testTrackerHoldsWindowBlurFromPageOnlyWhileCanvasFeedsDeck() throws {
        // Like Shadertoy, the page sets window.onblur before the tracker is injected (at load end).
        let harness = try TrackerScriptHarness(pageScript: """
            var pageEvents = [];
            window.onblur = function() { pageEvents.push('blur'); };
            window.onfocus = function() { pageEvents.push('focus'); };
        """)
        func pageEvents(after script: String) -> String {
            harness.eval("pageEvents = []; \(script)")
            return harness.context.evaluateScript("pageEvents.join(',')")?.toString() ?? ""
        }

        // Not on a Deck, or on a Deck in Video mode: focus changes reach the page as usual.
        XCTAssertEqual(pageEvents(after: "__setWindowFocused(true); __setWindowFocused(false);"), "focus,blur")
        XCTAssertEqual(pageEvents(after: "window.__vjdeckSetDeckOutput(true);"), "")
        XCTAssertEqual(pageEvents(after: "__setWindowFocused(true); __setWindowFocused(false);"), "focus,blur")
        XCTAssertEqual(pageEvents(after: "window.__vjdeckSetDeckOutput(false);"), "")

        // Canvas mode without a Deck: still as usual.
        XCTAssertEqual(pageEvents(after: "window.__vjdeckSetSourceMode('canvas');"), "")
        XCTAssertEqual(pageEvents(after: "__setWindowFocused(true); __setWindowFocused(false);"), "focus,blur")

        // Routed while the window is unfocused: the page that stopped on blur is told to resume.
        XCTAssertEqual(pageEvents(after: "window.__vjdeckSetDeckOutput(true);"), "focus")
        // While the canvas feeds the Deck, the page never sees the window lose focus.
        XCTAssertEqual(pageEvents(after: "__setWindowFocused(true); __setWindowFocused(false);"), "focus")
        XCTAssertFalse(harness.evalBool("document.hasFocus()"))
        // The output ends while unfocused: the page gets the blur it missed.
        XCTAssertEqual(pageEvents(after: "window.__vjdeckSetDeckOutput(false);"), "blur")

        // Switching to Video mode ends the hold the same way.
        XCTAssertEqual(pageEvents(after: "window.__vjdeckSetDeckOutput(true);"), "focus")
        XCTAssertEqual(pageEvents(after: "window.__vjdeckSetSourceMode('video');"), "blur")

        // The output ends while the window is focused: nothing to deliver.
        XCTAssertEqual(pageEvents(after: "window.__vjdeckSetSourceMode('canvas');"), "focus")
        XCTAssertEqual(pageEvents(after: "__setWindowFocused(true);"), "focus")
        XCTAssertEqual(pageEvents(after: "window.__vjdeckSetDeckOutput(false);"), "")
        XCTAssertEqual(pageEvents(after: "__setWindowFocused(false);"), "blur")

        // Handlers the page sets or adds after the tracker loaded are held back too, and reading
        // window.onblur still gives the page its own function.
        harness.eval("""
            window.onblur = function() { pageEvents.push('blur2'); };
            window.addEventListener('blur', function() { pageEvents.push('blurListener'); });
        """)
        XCTAssertTrue(harness.evalBool("String(window.onblur).indexOf('blur2') >= 0"))
        XCTAssertEqual(pageEvents(after: "window.__vjdeckSetDeckOutput(true);"), "focus")
        XCTAssertEqual(pageEvents(after: "__setWindowFocused(true); __setWindowFocused(false);"), "focus")
        XCTAssertEqual(pageEvents(after: "window.__vjdeckSetDeckOutput(false);"), "blur2,blurListener")

        // A focus event the page dispatches itself does not settle the blur the page is owed.
        XCTAssertEqual(pageEvents(after: "window.__vjdeckSetDeckOutput(true);"), "focus")
        XCTAssertEqual(pageEvents(after: "__setWindowFocused(true); __setWindowFocused(false);"), "focus")
        XCTAssertEqual(pageEvents(after: "window.dispatchEvent(new FocusEvent('focus'));"), "focus")
        XCTAssertFalse(harness.evalBool("document.hasFocus()"))
        XCTAssertEqual(pageEvents(after: "window.__vjdeckSetDeckOutput(false);"), "blur2,blurListener")
        // A blur the page dispatches itself reaches it even while held.
        XCTAssertEqual(pageEvents(after: "window.__vjdeckSetDeckOutput(true);"), "focus")
        XCTAssertEqual(pageEvents(after: "window.dispatchEvent(new FocusEvent('blur'));"), "blur2,blurListener")
        XCTAssertEqual(pageEvents(after: "window.__vjdeckSetDeckOutput(false);"), "blur2,blurListener")
    }

    /// Outside a hold the tracker must not change how the page's onblur runs: its place among the
    /// window's blur listeners, clearing and setting it again, and handlers with an own `call`.
    func testTrackerKeepsPageOnBlurOrderingAndCalls() throws {
        // The page has no onblur when the tracker loads.
        let harness = try TrackerScriptHarness(pageScript: "var pageEvents = [];")
        func pageEvents(after script: String) -> String {
            harness.eval("pageEvents = []; \(script)")
            return harness.context.evaluateScript("pageEvents.join(',')")?.toString() ?? ""
        }

        // A listener added before onblur is set runs first.
        harness.eval("""
            window.addEventListener('blur', function() { pageEvents.push('listener'); });
            window.onblur = function() { pageEvents.push('onblur'); };
        """)
        XCTAssertEqual(pageEvents(after: "__setWindowFocused(false);"), "listener,onblur")

        // Clearing and setting onblur again moves it after a listener added in between.
        harness.eval("""
            window.onblur = null;
            window.addEventListener('blur', function() { pageEvents.push('listener2'); });
            window.onblur = function() { pageEvents.push('onblur2'); };
        """)
        XCTAssertTrue(harness.evalBool("window.onblur !== null"))
        XCTAssertEqual(pageEvents(after: "__setWindowFocused(false);"), "listener,listener2,onblur2")
        harness.eval("window.onblur = null;")
        XCTAssertTrue(harness.evalBool("window.onblur === null"))
        XCTAssertEqual(pageEvents(after: "__setWindowFocused(false);"), "listener,listener2")

        // A handler whose own `call` property is replaced still runs, with the window as `this`.
        harness.eval("""
            var handler = function() { pageEvents.push(this === window ? 'own-call-ok' : 'wrong-this'); };
            handler.call = null;
            window.onblur = handler;
        """)
        XCTAssertEqual(pageEvents(after: "__setWindowFocused(false);"), "listener,listener2,own-call-ok")
    }

    @MainActor
    func testDeckRoutingTellsTrackerTheTabFeedsADeck() throws {
        let capture = WebBrowserCaptureService.shared
        let previousDecks = PlaylistViewModel.shared.activeDecks
        defer {
            PlaylistViewModel.shared.activeDecks = previousDecks
            capture.setStateForTesting(isAvailable: false, pixelBuffer: nil)
        }

        let surface = try makeTestIOSurface(width: 32, height: 18, bgra: (0, 255, 0, 255))
        let pb = try XCTUnwrap(WebBrowserIOSurfaceExtractor.wrapInPixelBuffer(surface))
        let deck = PlayerViewModel()
        defer { deck.cleanup() }
        PlaylistViewModel.shared.activeDecks = [1: deck]

        let vm = WebBrowserViewModel(captureService: capture)
        let tab = vm.selectedTab
        let page = RecordingPageController()
        tab.pageController = page
        capture.setStateForTesting(isAvailable: true, pixelBuffer: pb, pageTitle: tab.title, tabID: tab.id)

        vm.toggleDeckRouting(1)
        XCTAssertTrue(tab.isRoutedToDeck)
        XCTAssertTrue(page.scripts.contains("window.__vjdeckSetDeckOutput && window.__vjdeckSetDeckOutput(true);"))

        // A new page in the tab learns the state again once it loads.
        page.scripts.removeAll()
        vm.handleNavigationFinish(for: tab.id)
        XCTAssertTrue(page.scripts.contains("window.__vjdeckSetDeckOutput && window.__vjdeckSetDeckOutput(true);"))

        page.scripts.removeAll()
        vm.toggleDeckRouting(1)
        XCTAssertFalse(tab.isRoutedToDeck)
        XCTAssertTrue(page.scripts.contains("window.__vjdeckSetDeckOutput && window.__vjdeckSetDeckOutput(false);"))
        XCTAssertFalse(page.scripts.contains { $0.contains("__vjdeckSetDeckOutput(true)") })
    }

    func testTrackerReportsNiconicoLiveOnAirAsLiveImmediately() throws {
        let harness = try TrackerScriptHarness()

        harness.eval("""
            var __niconicoStatus = 'ON_AIR';
            window.location = {
              hostname: 'live.nicovideo.jp',
              pathname: '/watch/lv1',
              href: 'https://live.nicovideo.jp/watch/lv1'
            };
            document.getElementById = function(id) {
              if (id !== 'embedded-data') return null;
              return { getAttribute: function() { return JSON.stringify({ program: { status: __niconicoStatus } }); } };
            };
            const nicoVideo = __makeVideo('nico', { paused: false, currentSrc: 'blob:https://live.nicovideo.jp/a' });
            nicoVideo.duration = 20.0;
            __setVideos([nicoVideo]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastPayload?["isLive"] as? Bool, true)
        XCTAssertEqual(harness.lastPayload?["duration"] as? Double, 0)

        // A promo clip on the same page is not the program's MSE player.
        harness.eval("""
            const promo = __makeVideo('promo', { paused: false, currentSrc: 'https://example.com/promo.mp4' });
            promo.duration = 15.0;
            __setVideos([promo]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastPayload?["isLive"] as? Bool, false)
        XCTAssertEqual(harness.lastPayload?["duration"] as? Double, 15.0)

        // A page opened in the waiting room picks up the broadcast once its status says ON_AIR.
        harness.eval("""
            __niconicoStatus = 'RELEASED';
            window.location = {
              hostname: 'live.nicovideo.jp',
              pathname: '/watch/lv3',
              href: 'https://live.nicovideo.jp/watch/lv3'
            };
            const waiting = __makeVideo('waiting', { paused: false, currentSrc: 'blob:https://live.nicovideo.jp/c' });
            waiting.duration = 20.0;
            __setVideos([waiting]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastPayload?["isLive"] as? Bool, false)
        harness.eval("__niconicoStatus = 'ON_AIR'; __now += 6000; window.__vjdeckForceReport();")
        XCTAssertEqual(harness.lastPayload?["isLive"] as? Bool, true)

        // Props still describing the first program after an in-page move to another program are
        // not trusted.
        harness.eval("""
            __niconicoStatus = 'ON_AIR';
            var __niconicoPropsID = 'lv3';
            document.getElementById = function(id) {
              if (id !== 'embedded-data') return null;
              return { getAttribute: function() {
                return JSON.stringify({ program: { nicoliveProgramId: __niconicoPropsID, status: __niconicoStatus } });
              } };
            };
            window.location = {
              hostname: 'live.nicovideo.jp',
              pathname: '/watch/lv4',
              href: 'https://live.nicovideo.jp/watch/lv4'
            };
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastPayload?["isLive"] as? Bool, false)
        XCTAssertEqual(harness.lastPayload?["duration"] as? Double, 20.0)

        // A timeshift (ended program) page plays as a VOD.
        harness.eval("""
            __niconicoStatus = 'ENDED';
            __niconicoPropsID = 'lv2';
            window.location = {
              hostname: 'live.nicovideo.jp',
              pathname: '/watch/lv2',
              href: 'https://live.nicovideo.jp/watch/lv2'
            };
            const timeshift = __makeVideo('ts', { paused: false, currentSrc: 'blob:https://live.nicovideo.jp/b' });
            timeshift.duration = 300.0;
            __setVideos([timeshift]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastPayload?["isLive"] as? Bool, false)
        XCTAssertEqual(harness.lastPayload?["duration"] as? Double, 300.0)
    }

    func testTrackerPreservesTabMutedPiPAndAudioTelemetry() throws {
        let harness = try TrackerScriptHarness()

        // Tab mute relies on CEF's browser-level mute without mutating DOM `.muted`.
        harness.eval("""
            const mainVideo = __makeVideo('main', { rectW: 1280, rectH: 720, muted: false, paused: false });
            __setVideos([mainVideo]);
            window.__vjdeckForceReport();
            window.__vjdeckSetMuted(true);

            mainVideo.__rect = { width: 320, height: 180 };
            const heroBanner = __makeVideo('banner', { rectW: 1280, rectH: 400, muted: true, paused: false });
            __setVideos([heroBanner, mainVideo]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "main")
        XCTAssertEqual(harness.lastPayload?["isMuted"] as? Bool, true)
        XCTAssertEqual(harness.lastPayload?["audible"] as? Bool, false)
        XCTAssertEqual(harness.lastPayload?["audibleIfUnmuted"] as? Bool, true)
        XCTAssertEqual(harness.evalBool("mainVideo.muted"), false)
        XCTAssertEqual(harness.evalBool("heroBanner.muted"), true)

        // If the page reuses an element as muted while tab-muted, lifting tab mute leaves it muted
        // and audio telemetry must not report `audibleIfUnmuted: true` for page-muted banners.
        harness.eval("""
            mainVideo.muted = true;
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastPayload?["audible"] as? Bool, false)
        XCTAssertEqual(harness.lastPayload?["audibleIfUnmuted"] as? Bool, false)

        harness.eval("window.__vjdeckSetMuted(false);")
        XCTAssertEqual(harness.evalBool("mainVideo.muted"), true)
        XCTAssertEqual(harness.evalBool("heroBanner.muted"), true)
    }

    func testTrackerPreservesSiteMutedAndZeroVolumeMiniplayerAcrossDeckPause() throws {
        let harness = try TrackerScriptHarness()

        // Site-muted miniplayer stays targeted across Deck Pause, Seek, and Play.
        harness.eval("""
            const mainVideo = __makeVideo('main', { rectW: 1280, rectH: 720, muted: true, paused: false });
            __setVideos([mainVideo]);
            window.__vjdeckForceReport();

            mainVideo.__rect = { width: 320, height: 180 };
            const heroBanner = __makeVideo('banner', { rectW: 1280, rectH: 400, muted: true, paused: false });
            __setVideos([heroBanner, mainVideo]);
            window.__vjdeckForceReport();

            window.__vjdeckTogglePlayPause();
            window.__vjdeckForceReport();
            window.__vjdeckSeek(33);
        """)
        XCTAssertEqual(harness.lastBlittedID, "main")
        XCTAssertEqual(harness.evalBool("mainVideo.paused"), true)
        XCTAssertEqual(harness.evalDouble("mainVideo.currentTime"), 33, accuracy: 0.001)
        XCTAssertEqual(harness.evalDouble("heroBanner.currentTime"), 12, accuracy: 0.001)

        // Pressing Play resumes the original miniplayer, not the banner.
        harness.eval("""
            window.__vjdeckTogglePlayPause();
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.evalBool("mainVideo.paused"), false)

        // At Deck volume 0, pausing and then raising volume unmutes/targets mainVideo, never heroBanner.
        harness.eval("""
            window.__vjdeckSetVolume(0);
            window.__vjdeckTogglePlayPause();
            window.__vjdeckForceReport();
            window.__vjdeckSetVolume(0.7);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "main")
        XCTAssertEqual(harness.evalBool("mainVideo.muted"), false)
        XCTAssertEqual(harness.evalBool("heroBanner.muted"), true)
    }

    func testTrackerAllowsNewForegroundAudiblePlayerToTakeOver() throws {
        let harness = try TrackerScriptHarness()

        harness.eval("""
            const cornerVideo = __makeVideo('corner', { rectW: 320, rectH: 180, muted: false, paused: false });
            __setVideos([cornerVideo]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "corner")

        // Starting a new full-size audible player while an unpinned corner player is still playing
        // switches output and Deck controls to the new foreground player.
        harness.eval("""
            const foreground = __makeVideo('foreground', { rectW: 1280, rectH: 720, muted: false, paused: false });
            __setVideos([cornerVideo, foreground]);
            window.__vjdeckForceReport();
            window.__vjdeckSeek(48);
        """)
        XCTAssertEqual(harness.lastBlittedID, "foreground")
        XCTAssertEqual(harness.evalDouble("foreground.currentTime"), 48, accuracy: 0.001)
        XCTAssertEqual(harness.evalDouble("cornerVideo.currentTime"), 12, accuracy: 0.001)
    }

    func testTrackerPrefersVisibleVideoOverHiddenAudibleVideo() throws {
        let harness = try TrackerScriptHarness()

        // Zero-area or `visibility: hidden` unmuted videos must not beat a visible video.
        harness.eval("""
            const zeroArea = __makeVideo('zero', { rectW: 0, rectH: 0, muted: false, paused: false });
            const hiddenVis = __makeVideo('hidden', { rectW: 640, rectH: 360, muted: false, paused: false, visibility: 'hidden' });
            const visibleMuted = __makeVideo('visible', { rectW: 1280, rectH: 720, muted: true, paused: false });
            __setVideos([zeroArea, hiddenVis, visibleMuted]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "visible")

        // Fallback still works when a hidden video is the only source on the page.
        harness.eval("""
            __setVideos([hiddenVis]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "hidden")
    }

    func testTrackerHandsOverPausedContentToSeparateMutedAd() throws {
        let harness = try TrackerScriptHarness()

        harness.eval("""
            const content = __makeVideo('content', { rectW: 1280, rectH: 720, muted: false, paused: false });
            __setVideos([content]);
            window.__vjdeckForceReport();

            content.paused = true;
            const adVideo = __makeVideo('ad', { rectW: 1280, rectH: 720, muted: true, paused: false, adContainer: true });
            __setVideos([content, adVideo]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "ad")
        XCTAssertEqual(harness.lastPayload?["isAdPlaying"] as? Bool, true)

        // When the ad finishes and content resumes, output switches back to content.
        harness.eval("""
            adVideo.paused = true;
            content.paused = false;
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "content")
        XCTAssertEqual(harness.lastPayload?["isAdPlaying"] as? Bool, false)
    }

    func testTrackerSuspendsLoopDuringSiteAds() throws {
        let adSelectors = [
            "video[title=\"Advertisement\"]", // Google IMA ad video (Niconico)
            "#preAdPlayerWrapper", "#midAdPlayerWrapper", ".webplayer-internal-core-ad-ui", // CHZZK
            "video#da_video", // SOOP
        ]
        for wrapper in adSelectors {
            let harness = try TrackerScriptHarness()

            harness.eval("""
                const adVideo = __makeVideo('ad', {
                  rectW: 1280, rectH: 720, muted: false, paused: false, loop: true, adWrapper: '\(wrapper)'
                });
                __setVideos([adVideo]);
                window.__vjdeckForceReport();
            """)
            XCTAssertEqual(harness.lastBlittedID, "ad", wrapper)
            XCTAssertEqual(harness.lastPayload?["isAdPlaying"] as? Bool, true, wrapper)
            XCTAssertEqual(harness.evalBool("adVideo.loop"), false, wrapper)

            // Content after the ad loops again.
            harness.eval("""
                adVideo.paused = true;
                const content = __makeVideo('content', { rectW: 1280, rectH: 720, muted: false, paused: false });
                __setVideos([adVideo, content]);
                window.__vjdeckForceReport();
            """)
            XCTAssertEqual(harness.lastBlittedID, "content", wrapper)
            XCTAssertEqual(harness.lastPayload?["isAdPlaying"] as? Bool, false, wrapper)
            XCTAssertEqual(harness.evalBool("content.loop"), true, wrapper)
        }
    }

    func testTrackerKeepsPausedContentOverPausedLeftoverAd() throws {
        let harness = try TrackerScriptHarness()

        // SOOP keeps its ad <video> on the page after the pre-roll. Pausing muted content from the
        // Deck must not hand output to that larger, paused ad.
        harness.eval("""
            const content = __makeVideo('content', { rectW: 960, rectH: 540, muted: true, paused: false });
            __setVideos([content]);
            window.__vjdeckForceReport();

            content.paused = true;
            const leftoverAd = __makeVideo('ad', {
              rectW: 1280, rectH: 720, muted: true, paused: true, adWrapper: 'video#da_video'
            });
            __setVideos([content, leftoverAd]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "content")
        XCTAssertEqual(harness.lastPayload?["isAdPlaying"] as? Bool, false)
    }

    func testTrackerKeepsContentLoopingInsideChzzkAdBreakRoot() throws {
        let harness = try TrackerScriptHarness()

        // pzp puts `pzp-pc--adbreak` on the root that also holds the content video.
        harness.eval("""
            const content = __makeVideo('content', {
              rectW: 1280, rectH: 720, muted: false, paused: false, adWrapper: '.pzp-pc--adbreak'
            });
            __setVideos([content]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "content")
        XCTAssertEqual(harness.lastPayload?["isAdPlaying"] as? Bool, false)
        XCTAssertTrue(harness.evalBool("content.loop"))
    }

    func testTrackerPreservesPausedMiniplayerAcrossCORSReload() throws {
        let harness = try TrackerScriptHarness()

        harness.eval("""
            const mainVideo = __makeVideo('main', {
              rectW: 320, rectH: 180, muted: false, paused: true, crossOrigin: null,
              currentSrc: 'https://v.animethemes.moe/test.webm'
            });
            const heroBanner = __makeVideo('banner', { rectW: 1280, rectH: 400, muted: true, paused: false });
            __setVideos([mainVideo]);
            window.__vjdeckForceReport();
            __setVideos([heroBanner, mainVideo]);
            window.__vjdeckForceReport();

            // Simulate CORS upgrade reload while paused: `load()` drops readyState to 0, then
            // `loadedmetadata` fires at readyState 1 before a decodable frame exists.
            window.__vjdeckCorsUpgradeReady('https://v.animethemes.moe/test.webm');
            mainVideo.readyState = 1;
            mainVideo.networkState = HTMLMediaElement.NETWORK_LOADING;
            mainVideo.__dispatch('loadedmetadata');
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "main")

        // Once the first frame decodes, Deck seek still targets the reloaded miniplayer.
        harness.eval("""
            mainVideo.readyState = 4;
            mainVideo.__dispatch('loadeddata');
            window.__vjdeckForceReport();
            window.__vjdeckSeek(61);
        """)
        XCTAssertEqual(harness.lastBlittedID, "main")
        XCTAssertEqual(harness.evalDouble("mainVideo.currentTime"), 61, accuracy: 0.001)
        XCTAssertEqual(harness.evalDouble("heroBanner.currentTime"), 12, accuracy: 0.001)
    }

    func testTrackerCORSReloadPreservesPendingAutoplayAndRespectsExplicitPause() throws {
        let harness = try TrackerScriptHarness()

        // Cold load: `<video autoplay>` hits readyState 2 (loadeddata) before autoplay starts at
        // HAVE_ENOUGH_DATA, so `paused` is still true at t=0 with `played.length === 0`.
        harness.eval("""
            const v = __makeVideo('dandadan', {
              rectW: 1280, rectH: 720, muted: false, paused: true, autoplay: true,
              currentTime: 0, playedLength: 0, crossOrigin: null,
              currentSrc: 'https://v.animethemes.moe/Dandadan-OP1.webm'
            });
            __setVideos([v]);
            window.__vjdeckForceReport();
            window.__vjdeckCorsUpgradeReady('https://v.animethemes.moe/Dandadan-OP1.webm');
            v.readyState = 1;
            v.__dispatch('loadedmetadata');
        """)
        XCTAssertEqual(harness.evalBool("v.paused"), false)

        // If the user explicitly paused an autoplay video at t=0 before CORS reload, keep it paused.
        harness.eval("""
            const pausedAtStart = __makeVideo('pausedAutoplay', {
              rectW: 1280, rectH: 720, muted: false, paused: true, autoplay: true,
              currentTime: 0, playedLength: 0, crossOrigin: null,
              currentSrc: 'https://v.animethemes.moe/Paused-OP1.webm'
            });
            __setVideos([pausedAtStart]);
            pausedAtStart.__dispatch('pause');
            window.__vjdeckForceReport();
            window.__vjdeckCorsUpgradeReady('https://v.animethemes.moe/Paused-OP1.webm');
            pausedAtStart.readyState = 1;
            pausedAtStart.__dispatch('loadedmetadata');
        """)
        XCTAssertEqual(harness.evalBool("pausedAtStart.paused"), true)
    }

    func testTrackerRetargetedCORSUpgradeResumesAutoplayOnSPANavigation() throws {
        let harness = try TrackerScriptHarness()

        // SPA navigation reuses an already CORS-upgraded `<video autoplay>` for a new media URL.
        harness.eval("""
            const v = __makeVideo('player', {
              rectW: 1280, rectH: 720, muted: false, paused: false, autoplay: true,
              currentTime: 0, playedLength: 0, crossOrigin: null,
              currentSrc: 'https://v.animethemes.moe/CyberpunkEdgerunners2-ED1.webm'
            });
            __setVideos([v]);
            window.__vjdeckForceReport();
            window.__vjdeckCorsUpgradeReady('https://v.animethemes.moe/CyberpunkEdgerunners2-ED1.webm');
            v.readyState = 4;
            v.__dispatch('loadedmetadata');

            v.currentSrc = 'https://v.animethemes.moe/Dandadan-OP1.webm';
            v.__dispatch('loadstart');
        """)
        XCTAssertEqual(harness.evalBool("v.crossOrigin === null"), true)
        XCTAssertEqual(harness.evalBool("v.paused"), false)
    }

    func testTrackerSwitchesFromMutedBannerToRecreatedSmallerAudiblePiP() throws {
        let harness = try TrackerScriptHarness()

        // Even if a site remounts a brand-new <video> for PiP and the homepage muted banner
        // finishes buffering first, the smaller audible PiP video takes over as soon as ready.
        harness.eval("""
            const heroBanner = __makeVideo('banner', { rectW: 1280, rectH: 400, muted: true, paused: false });
            __setVideos([heroBanner]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "banner")

        harness.eval("""
            const pipVideo = __makeVideo('pip', { rectW: 320, rectH: 180, muted: false, paused: false });
            __setVideos([heroBanner, pipVideo]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "pip")
    }

    func testTrackerSwitchesFromMutedBannerToRecreatedPiPWhileTabMuted() throws {
        let harness = try TrackerScriptHarness()

        harness.eval("""
            window.__vjdeckSetMuted(true);
            const heroBanner = __makeVideo('banner', { rectW: 1280, rectH: 400, muted: true, paused: false });
            __setVideos([heroBanner]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "banner")

        harness.eval("""
            const pipVideo = __makeVideo('pip', { rectW: 320, rectH: 180, muted: false, paused: false });
            __setVideos([heroBanner, pipVideo]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "pip")
        XCTAssertEqual(harness.lastPayload?["isMuted"] as? Bool, true)
        XCTAssertEqual(harness.evalBool("pipVideo.muted"), false)

        harness.eval("window.__vjdeckForceReport();")
        XCTAssertEqual(harness.lastBlittedID, "pip")
    }

    func testTrackerPrioritizesNativePictureInPictureIncludingShadowRoot() throws {
        let harness = try TrackerScriptHarness()

        harness.eval("""
            const bigVideo = __makeVideo('big', { rectW: 1280, rectH: 720, muted: false, paused: false });
            const shadowRoot = { pictureInPictureElement: null };
            const pipVideo = __makeVideo('pip', { rectW: 320, rectH: 180, muted: false, paused: false, rootNode: shadowRoot });
            __setVideos([bigVideo, pipVideo]);
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "big")

        harness.eval("""
            shadowRoot.pictureInPictureElement = pipVideo;
            window.__vjdeckForceReport();
        """)
        XCTAssertEqual(harness.lastBlittedID, "pip")
    }

    func testTrackerCapturesSourceSnapshotsAndSelectsByStableID() throws {
        let harness = try TrackerScriptHarness()

        harness.eval("""
            const mainVideo = __makeVideo('main', { rectW: 1280, rectH: 720, muted: false, paused: false });
            const taintedVideo = __makeVideo('tainted', { rectW: 640, rectH: 360, muted: true, paused: false });
            taintedVideo.__tainted = true;
            const secondVideo = __makeVideo('second', { rectW: 640, rectH: 360, muted: true, paused: true });
            __setVideos([mainVideo, taintedVideo, secondVideo]);
            window.__vjdeckForceReport();
            window.__vjdeckStartPreviewAtlas();
        """)

        let snapshot = try XCTUnwrap(harness.lastSnapshotPayload)
        XCTAssertEqual(snapshot["type"] as? String, "sourceSnapshots")
        XCTAssertEqual(snapshot["mode"] as? String, "video")
        XCTAssertEqual((snapshot["count"] as? NSNumber)?.intValue, 3)
        XCTAssertEqual((snapshot["atlasCols"] as? NSNumber)?.intValue, 3)
        XCTAssertEqual((snapshot["atlasRows"] as? NSNumber)?.intValue, 1)

        let items = try XCTUnwrap(snapshot["items"] as? [[String: Any]])
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items[0]["isActive"] as? Bool, true)
        XCTAssertEqual(items[0]["hasFrame"] as? Bool, true)
        XCTAssertEqual(items[0]["corsBlocked"] as? Bool, false)

        // Tainted video reports corsBlocked without breaking WebGL2 blits for the next candidate.
        XCTAssertEqual(items[1]["corsBlocked"] as? Bool, true)
        XCTAssertEqual(items[1]["hasFrame"] as? Bool, false)

        XCTAssertEqual(items[2]["corsBlocked"] as? Bool, false)
        XCTAssertEqual(items[2]["hasFrame"] as? Bool, true)

        let secondID = try XCTUnwrap((items[2]["id"] as? NSNumber)?.intValue)
        harness.eval("""
            window.__vjdeckSelectSource(\(secondID));
            window.__vjdeckCaptureSourceSnapshots();
        """)
        XCTAssertEqual(harness.lastBlittedID, "second")

        let updatedItems = try XCTUnwrap(harness.lastSnapshotPayload?["items"] as? [[String: Any]])
        let selected = try XCTUnwrap(updatedItems.first { ($0["id"] as? NSNumber)?.intValue == secondID })
        XCTAssertEqual(selected["isActive"] as? Bool, true)
        XCTAssertEqual((harness.lastPayload?["activeIndex"] as? NSNumber)?.intValue, 2)

        // Stopping preview closes the popup and ignores late one-shot snapshot requests.
        harness.eval("window.__vjdeckStopPreviewAtlas();")
        XCTAssertEqual(harness.evalBool("__lastAtlasWindow.closed"), true)
    }

    func testTrackerStaleSelectionDoesNotSwitchToAnotherSource() throws {
        let harness = try TrackerScriptHarness()

        harness.eval("""
            const a = __makeVideo('a', { rectW: 1280, rectH: 720, muted: false, paused: false });
            const b = __makeVideo('b', { rectW: 640, rectH: 360, muted: true, paused: false });
            const c = __makeVideo('c', { rectW: 640, rectH: 360, muted: true, paused: true });
            __setVideos([a, b, c]);
            window.__vjdeckForceReport();
            window.__vjdeckStartPreviewAtlas();
        """)
        XCTAssertEqual(harness.lastBlittedID, "a")

        let items = try XCTUnwrap(harness.lastSnapshotPayload?["items"] as? [[String: Any]])
        let bID = try XCTUnwrap((items[1]["id"] as? NSNumber)?.intValue)

        // B disappears before the user clicks B's stale card; C moves into index 1.
        harness.eval("""
            __setVideos([a, c]);
            window.__vjdeckSelectSource(\(bID));
        """)
        // Live Deck must stay on A (never jump to C), and picker snapshot refreshes to 2 sources.
        XCTAssertEqual(harness.lastBlittedID, "a")
        XCTAssertEqual((harness.lastSnapshotPayload?["count"] as? NSNumber)?.intValue, 2)
    }

    func testTrackerSkipsFailedWebGLUploadAndKeeps17thActiveSourceVisible() throws {
        let harness = try TrackerScriptHarness()

        // Non-throwing WebGL upload error must not draw previous tile's pixels or mark hasFrame.
        harness.eval("""
            const ok = __makeVideo('ok', { rectW: 1280, rectH: 720, muted: false, paused: false });
            const glErr = __makeVideo('glErr', { rectW: 640, rectH: 360, muted: true, paused: false });
            glErr.__glError = 1281; // GL_INVALID_VALUE
            __setVideos([ok, glErr]);
            window.__vjdeckForceReport();
            window.__vjdeckStartPreviewAtlas();
        """)
        let glItems = try XCTUnwrap(harness.lastSnapshotPayload?["items"] as? [[String: Any]])
        XCTAssertEqual(glItems[0]["hasFrame"] as? Bool, true)
        XCTAssertEqual(glItems[1]["hasFrame"] as? Bool, false)
        XCTAssertEqual(glItems[1]["corsBlocked"] as? Bool, false)
        XCTAssertEqual(harness.evalDouble("__atlasDrawCount"), 1, accuracy: 0.001)

        // With 17 candidates and #17 active, the 16-card preview atlas still includes #17.
        harness.eval("""
            window.__vjdeckStopPreviewAtlas();
            const many = [];
            for (let i = 0; i < 17; i++) {
              many.push(__makeVideo('v' + i, { rectW: 640, rectH: 360, muted: true, paused: i !== 16 }));
            }
            // All playing so rank order is deterministic, then pin the 17th element via cycling/selection.
            for (let i = 0; i < 17; i++) many[i].paused = false;
            __setVideos(many);
            window.__vjdeckForceReport();
            for (let i = 0; i < 16; i++) window.__vjdeckSelectNextSource();
            window.__vjdeckStartPreviewAtlas();
        """)
        XCTAssertEqual(harness.lastBlittedID, "v16")
        let manyItems = try XCTUnwrap(harness.lastSnapshotPayload?["items"] as? [[String: Any]])
        XCTAssertEqual(manyItems.count, 16)
        let activeInAtlas = manyItems.first { ($0["isActive"] as? Bool) == true }
        XCTAssertNotNil(activeInAtlas)
        XCTAssertEqual((activeInAtlas?["index"] as? NSNumber)?.intValue, 16)
    }

    @MainActor
    func testViewModelValidatesSourceSnapshotsAndGatesPreviewAtlasLifecycle() throws {
        let capture = WebBrowserCaptureService.shared
        defer { capture.setStateForTesting(isAvailable: false, pixelBuffer: nil) }

        let vm = WebBrowserViewModel(captureService: capture)
        let tab = vm.selectedTab
        let recorder = RecordingPageController()
        vm.attachPageController(recorder, for: tab.id)

        // Snapshots and paints are ignored before preview starts.
        capture.activate()
        let surface = try makeTestIOSurface(width: 528, height: 148, bgra: (40, 80, 120, 255))
        capture.deliverPreviewAtlasIOSurface(surface, for: tab.id)
        XCTAssertNil(WebBrowserSharedFrameStore.shared.copyLatestPreviewAtlasPixelBuffer(for: tab.id))

        tab.startDetectedSourcePreview(captureService: capture)
        tab.requestDetectedSourceSnapshots()
        tab.selectDetectedSource(id: 42)
        XCTAssertEqual(recorder.previewAtlasAllowedHistory, [true])
        XCTAssertTrue(recorder.scripts.contains { $0.contains("__vjdeckStartPreviewAtlas") })
        XCTAssertTrue(recorder.scripts.contains { $0.contains("__vjdeckCaptureSourceSnapshots") })
        XCTAssertTrue(recorder.scripts.contains { $0.contains("__vjdeckSelectSource(42)") })

        // Reject hostile/overflowing atlas dimensions, duplicate IDs, and out-of-range tiles.
        vm.handleTrackerMessage([
            "type": "sourceSnapshots",
            "mode": "video",
            "atlasCols": Int.max,
            "atlasRows": Int.max,
            "items": [],
        ], for: tab.id)
        XCTAssertTrue(tab.detectedSources.isEmpty)
        XCTAssertNil(recorder.lastPreviewAtlasSize)

        vm.handleTrackerMessage([
            "type": "sourceSnapshots",
            "mode": "video",
            "atlasCols": 2,
            "atlasRows": 1,
            "items": [
                ["id": 10, "index": 0, "tileIndex": 0, "width": 1920, "height": 1080],
                ["id": 10, "index": 1, "tileIndex": 1, "width": 1280, "height": 720],
            ],
        ], for: tab.id)
        XCTAssertTrue(tab.detectedSources.isEmpty)

        // Direct UV calculation never traps even if constructed with out-of-range geometry.
        let extremeItem = WebBrowserDetectedSourceItem(
            id: 1, index: 0, tileIndex: 999, atlasCols: Int.max, atlasRows: Int.max,
            sourceMode: .video, width: 100, height: 100, isActive: false, isPlaying: false,
            isMuted: false, isAudible: false, isPiP: false, currentTime: 0, duration: 0,
            isLiveStream: true, isCORSBlocked: false, hasFrame: false
        )
        XCTAssertEqual(extremeItem.atlasUVRect.width, 0.25, accuracy: 0.0001)
        XCTAssertEqual(extremeItem.atlasUVRect.height, 0.25, accuracy: 0.0001)

        // Valid snapshot derives pixel size natively (ignoring hostile atlasWidth/atlasHeight).
        vm.handleTrackerMessage([
            "type": "sourceSnapshots",
            "mode": "video",
            "count": 2,
            "activeIndex": 0,
            "atlasCols": 2,
            "atlasRows": 1,
            "atlasWidth": 999999,
            "atlasHeight": 999999,
            "items": [
                [
                    "id": 10,
                    "index": 0,
                    "tileIndex": 0,
                    "mode": "video",
                    "width": 1920,
                    "height": 1080,
                    "isActive": true,
                    "isPlaying": true,
                    "isMuted": false,
                    "isAudible": true,
                    "isPiP": false,
                    "currentTime": 12.0,
                    "duration": 90.0,
                    "isLive": false,
                    "corsBlocked": false,
                    "hasFrame": true,
                ],
                [
                    "id": 20,
                    "index": 1,
                    "tileIndex": 1,
                    "mode": "video",
                    "width": 1280,
                    "height": 720,
                    "isActive": false,
                    "isPlaying": true,
                    "isMuted": true,
                    "isAudible": false,
                    "isPiP": false,
                    "currentTime": 0.0,
                    "duration": 0.0,
                    "isLive": true,
                    "corsBlocked": false,
                    "hasFrame": true,
                ],
            ],
        ], for: tab.id)

        XCTAssertEqual(recorder.lastPreviewAtlasSize?.width, 528)
        XCTAssertEqual(recorder.lastPreviewAtlasSize?.height, 148)
        XCTAssertEqual(tab.detectedSources.count, 2)
        XCTAssertEqual(tab.detectedSources[0].atlasUVRect, CGRect(x: 0.0, y: 0.0, width: 0.5, height: 1.0))
        XCTAssertEqual(tab.detectedSources[1].atlasUVRect, CGRect(x: 0.5, y: 0.0, width: 0.5, height: 1.0))

        // Preview atlas IOSurface is copied into an owned CVPixelBuffer independent of the source surface.
        capture.deliverPreviewAtlasIOSurface(surface, for: tab.id)
        let copied = try XCTUnwrap(WebBrowserSharedFrameStore.shared.copyLatestPreviewAtlasPixelBuffer(for: tab.id))
        let copiedSurface = try XCTUnwrap(CVPixelBufferGetIOSurface(copied)?.takeUnretainedValue())
        XCTAssertNotEqual(IOSurfaceGetID(copiedSurface), IOSurfaceGetID(surface))

        // Mutating the source surface after delivery must not alter the owned preview atlas copy.
        IOSurfaceLock(surface, [], nil)
        let srcBase = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
        srcBase[0] = 250; srcBase[1] = 250; srcBase[2] = 250; srcBase[3] = 255
        IOSurfaceUnlock(surface, [], nil)

        CVPixelBufferLockBaseAddress(copied, .readOnly)
        let dstBase = try XCTUnwrap(CVPixelBufferGetBaseAddress(copied)).assumingMemoryBound(to: UInt8.self)
        XCTAssertEqual([dstBase[0], dstBase[1], dstBase[2], dstBase[3]], [40, 80, 120, 255])
        CVPixelBufferUnlockBaseAddress(copied, .readOnly)

        // Stopping preview closes the atlas, clears metadata & buffer, and rejects late paints.
        tab.stopDetectedSourcePreview(captureService: capture)
        XCTAssertEqual(recorder.previewAtlasAllowedHistory, [true, false])
        XCTAssertTrue(tab.detectedSources.isEmpty)
        XCTAssertNil(WebBrowserSharedFrameStore.shared.copyLatestPreviewAtlasPixelBuffer(for: tab.id))

        capture.deliverPreviewAtlasIOSurface(surface, for: tab.id)
        XCTAssertNil(WebBrowserSharedFrameStore.shared.copyLatestPreviewAtlasPixelBuffer(for: tab.id))
    }
}
