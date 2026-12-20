#pragma once

#import <Foundation/Foundation.h>

/// Retry and stall policy of the engine video export (VJDeckCEFVideoExport.mm). Swift and the test
/// bundle do not see CEF's headers, so the policy lives here, free of CEF types.
///
/// Nothing covers for an export that does not deliver: Decks keep its last frame. So an export is
/// never given up on, but retried at growing intervals instead of in a busy loop.

/// Delay before the `attempt`-th (from 0) Retarget of a paused export (NOT_A_VIDEO, NO_SURFACE,
/// INVALID_TARGET). The usual case, a video without metadata yet, ends within a few hundred ms; new
/// media or a new element retargets at once anyway (a new tracker token).
static inline double VJDeckVideoExportRetargetDelay(int attempt) {
    return attempt < 20 ? 0.3 : 5.0;
}

/// Delay before the `attempt`-th (from 0) new export after one finished (FRAME_GONE: the renderer
/// went away; CAPTURE_FAILED: GPU process lost, no GPU compositing, no capture buffers) or could not
/// be started.
static inline double VJDeckVideoExportRestartDelay(int attempt) {
    if (attempt <= 0) return 0.5;
    if (attempt == 1) return 1.0;
    if (attempt == 2) return 2.0;
    return 5.0;
}

/// How long the stall check watches a playing target for frames with new content: 1 s, doubled after
/// every stall restart that did not bring frames back, up to 30 s. A target that keeps delivering
/// nothing (or a video slower than one frame per window) is so restarted rarely, not in a loop.
static inline double VJDeckVideoExportStallWindow(int stallRestarts) {
    double window = 1.0;
    for (int i = 0; i < stallRestarts && window < 30.0; i++) window *= 2.0;
    return window < 30.0 ? window : 30.0;
}

typedef NS_ENUM(NSInteger, VJDeckVideoExportStallVerdict) {
    /// No frame with new content while the target played: restart the export.
    VJDeckVideoExportStallVerdictStalled = 0,
    /// One frame: a slow video, not a stall. The window stays as it is.
    VJDeckVideoExportStallVerdictSlow = 1,
    /// Frames flow: the export works, earlier failures are forgotten.
    VJDeckVideoExportStallVerdictFlowing = 2,
};

/// One window of the stall check: `newFrames` frames with new content arrived while the target played
/// throughout. A session's first frame (the current picture, sent at start) and the capturer's
/// resurrected last frame (its answer to a refresh without new content) are not counted.
static inline VJDeckVideoExportStallVerdict VJDeckVideoExportStallVerdictFor(uint64_t newFrames) {
    if (newFrames == 0) return VJDeckVideoExportStallVerdictStalled;
    return newFrames == 1 ? VJDeckVideoExportStallVerdictSlow : VJDeckVideoExportStallVerdictFlowing;
}
