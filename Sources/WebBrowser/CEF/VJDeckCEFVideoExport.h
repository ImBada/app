#pragma once

#import "VJDeckCEFInternal.h"

#include "include/cef_video_export.h"

namespace vjdeck::cef {

// MARK: - Engine-level <video> export (VJDeck's CEF build, CefBrowserHost::StartVideoExport)
//
// Every <video> a Deck shows comes from the engine export; the mirror popup only draws canvases
// (Canvas mode). The tracker picks the active <video> (in the page, a shadow root or a same-origin
// iframe) and stores it in `window.__vjdeckExportTarget`, then reports
// `__VJDECK_EXPORT__:{"target":bool,"token":n,"refresh":bool,"advancing":bool}` (the token changes
// when the element or its media changes). The tab's controller starts, retargets or stops one export
// per tab from those reports. The engine keeps exporting a video the page does not draw
// (display:none, visibility:hidden, zero size, scrolled far away).
//
// Frames arrive on CEF's capture thread and go to the tab delegate wrapped in CVPixelBuffers that
// carry the frame lease: Chromium reuses the buffer only after every holder (the frame store, and
// every Metal texture made from it until the command buffers reading it completed; see
// LeasedFrameTexture) released its pixel buffer. Nothing of the frame path runs on the main thread.
//
// While an export does not deliver, Decks keep its last frame (VJDeckCEFVideoExportPolicy.h):
// - paused (NOT_A_VIDEO, NO_SURFACE, INVALID_TARGET): Retarget again, quickly at first, then every 5 s;
//   new media or a new element retargets at once;
// - finished (FRAME_GONE, CAPTURE_FAILED) or not started: a new export after 0.5, 1, 2, then every 5 s;
// - playing, but no frame with new content for a window (1 s, growing after each restart that did
//   not help): a stall of unknown cause. The export is restarted and the stall logged.
//
// Exports run only while their tab is in demand (a Deck shows it, it is the selected tab, or its
// source preview is open; `SetDemand`), so hidden tabs hold no capture buffers.

/// Exports started and not yet finished (final status not delivered). Shutdown pumps until zero and
/// skips CefShutdown() if some remain.
int LiveVideoExportCount();
/// Releases every frame lease still attached to a pixel buffer, before CefShutdown(): the pixel
/// buffers stay valid, Chromium just may no longer keep their contents. Also waits (bounded) for
/// leases other threads are releasing right now; returns false if some were still being released.
bool ReleaseAllVideoFrameLeases();

class VJDeckVideoExportSession;

/// One tab's export. Main thread (the CEF UI thread) only.
class VJDeckVideoExportController : public CefBaseRefCounted {
public:
    // Out of line: VJDeckVideoExportSession is complete only in VJDeckCEFVideoExport.mm.
    VJDeckVideoExportController(NSUUID *tabID, __weak id<VJDeckCEFTabDelegate> delegate);
    ~VJDeckVideoExportController() override;

    /// A `__VJDECK_EXPORT__:` tracker report.
    /// `refresh`: re-send the current frame even if the video did not change (it may be paused).
    /// `advancing`: the target's playback time moves (playing, not seeking or starved).
    void HandleTrackerReport(CefRefPtr<CefBrowser> browser, bool hasTarget, int64_t token, bool refresh,
                             bool advancing);
    /// Whether anything shows this tab's video (a Deck, the selected tab, a source preview). Without
    /// demand the export stops; with it again, it starts over (its first frame comes at once).
    void SetDemand(bool demanded);
    /// Navigation started or the tab closes (`forgetBrowser`): stop and forget the tracker's target.
    void Reset(bool forgetBrowser = false);
    /// Called by the session on the UI thread.
    void HandleStatus(VJDeckVideoExportSession *session,
                      cef_video_export_status_t status,
                      const CefSize &naturalSize);

private:
    void Start();
    void StopSession();
    /// Retargets a paused export after the policy's delay.
    void ScheduleRetarget();
    /// Starts a new export after the policy's delay (the last one finished or did not start).
    void ScheduleRestart();
    /// (Re)starts the stall check from now if a playing target's export should deliver, else lets a
    /// pending check lapse.
    void RestartStallCheck();
    void ScheduleStallCheck(uint64_t generation);
    void StallCheckTick(uint64_t generation);

    NSUUID *tab_id_;
    __weak id<VJDeckCEFTabDelegate> delegate_;
    CefRefPtr<CefBrowser> browser_;
    CefRefPtr<VJDeckVideoExportSession> session_;
    CefRefPtr<CefVideoExport> export_;
    bool wants_target_ = false;
    bool demanded_ = false;
    bool advancing_ = false;       // the tracker's last `advancing`
    bool streaming_ = false;       // the current export reported STARTED and has not paused or been
                                   // retargeted to new media since
    bool restart_pending_ = false; // a new export waits for its delay (ScheduleRestart)
    int64_t token_ = -1;
    uint64_t retry_generation_ = 0; // bumped whenever pending retargets and restarts must be dropped
    uint64_t stall_generation_ = 0; // bumped whenever a pending stall check must lapse
    uint64_t stall_frames_ = 0;     // the session's new-content frame count at the window's start
    int retarget_attempts_ = 0;     // Retargets run since the token changed or frames last flowed
    int restart_attempts_ = 0;      // since frames last flowed (or navigation)
    int stall_restarts_ = 0;        // since frames last flowed (or the token changed)

    IMPLEMENT_REFCOUNTING(VJDeckVideoExportController);
};

} // namespace vjdeck::cef
