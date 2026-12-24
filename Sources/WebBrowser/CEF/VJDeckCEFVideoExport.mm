// The Web Browser is Apple silicon only (WebBrowserFeature): an Intel build leaves CEF out.
#if defined(__arm64__)

#import "VJDeckCEFVideoExport.h"
#import "VJDeckCEFVideoExportPolicy.h"

#import <CoreVideo/CoreVideo.h>
#include <os/log.h>
#include <unordered_set>

using namespace vjdeck::cef;

static const char *const kExportTargetExpression = "window.__vjdeckExportTarget";

namespace {

std::atomic<int> g_liveVideoExports{0};

os_log_t ExportLog() {
    static os_log_t log = os_log_create("VJDeck", "VideoExport");
    return log;
}

/// Per-session frame-rate logging, on when the app runs with VJDECK_VIDEO_EXPORT_STATS=1.
bool StatsEnabled() {
    static const bool enabled = [] {
        const char *value = getenv("VJDECK_VIDEO_EXPORT_STATS");
        return value && value[0] == '1';
    }();
    return enabled;
}

const char *StatusName(cef_video_export_status_t status) {
    switch (status) {
        case CEF_VIDEO_EXPORT_STATUS_STARTED: return "STARTED";
        case CEF_VIDEO_EXPORT_STATUS_NOT_A_VIDEO: return "NOT_A_VIDEO";
        case CEF_VIDEO_EXPORT_STATUS_NO_SURFACE: return "NO_SURFACE";
        case CEF_VIDEO_EXPORT_STATUS_INVALID_TARGET: return "INVALID_TARGET";
        case CEF_VIDEO_EXPORT_STATUS_FRAME_GONE: return "FRAME_GONE";
        case CEF_VIDEO_EXPORT_STATUS_STOPPED: return "STOPPED";
        case CEF_VIDEO_EXPORT_STATUS_CAPTURE_FAILED: return "CAPTURE_FAILED";
        default: return "?";
    }
}

bool IsFinalStatus(cef_video_export_status_t status) {
    return status == CEF_VIDEO_EXPORT_STATUS_FRAME_GONE || status == CEF_VIDEO_EXPORT_STATUS_STOPPED ||
           status == CEF_VIDEO_EXPORT_STATUS_CAPTURE_FAILED;
}

} // namespace

// MARK: - Frame lease attached to the pixel buffer

/// Holds one CefVideoFrameLease for as long as a CVPixelBuffer carries it as an attachment. The
/// last CFRelease of the pixel buffer (any thread) deallocates the box and hands the buffer back to
/// Chromium. Boxes are registered so shutdown can release the leases still held before CefShutdown.
@interface VJDeckVideoFrameLeaseBox : NSObject
- (void)releaseLease;
@end

namespace {
std::mutex g_leaseMutex;
std::unordered_set<void *> g_leaseBoxes;
size_t g_leaseBoxesMax = 0; // most leases held at once since the last stats line (g_leaseMutex)
int g_leasesReleasing = 0;  // taken out of the registry by a dealloc, release not finished (g_leaseMutex)
} // namespace

@implementation VJDeckVideoFrameLeaseBox {
    CefRefPtr<CefVideoFrameLease> _lease;
}

- (instancetype)initWithLease:(CefRefPtr<CefVideoFrameLease>)lease {
    self = [super init];
    if (self) {
        _lease = lease;
        std::lock_guard<std::mutex> lock(g_leaseMutex);
        g_leaseBoxes.insert((__bridge void *)self);
        g_leaseBoxesMax = std::max(g_leaseBoxesMax, g_leaseBoxes.size());
    }
    return self;
}

- (void)releaseLease {
    _lease = nullptr;
}

- (void)dealloc {
    CefRefPtr<CefVideoFrameLease> lease;
    {
        std::lock_guard<std::mutex> lock(g_leaseMutex);
        g_leaseBoxes.erase((__bridge void *)self);
        lease.swap(_lease);
        if (lease) g_leasesReleasing++;
    }
    if (!lease) return;
    // Released outside the registry lock: the release calls into libcef. Counted until it returned,
    // so shutdown does not run CefShutdown() under it (ReleaseAllVideoFrameLeases).
    lease = nullptr;
    std::lock_guard<std::mutex> lock(g_leaseMutex);
    g_leasesReleasing--;
}

@end

namespace vjdeck::cef {

int LiveVideoExportCount() {
    return g_liveVideoExports.load();
}

bool ReleaseAllVideoFrameLeases() {
    {
        std::lock_guard<std::mutex> lock(g_leaseMutex);
        for (void *raw : g_leaseBoxes) {
            [(__bridge VJDeckVideoFrameLeaseBox *)raw releaseLease];
        }
        g_leaseBoxes.clear();
    }
    // A pixel buffer freed on a render thread just before may still be inside its lease's release.
    // Such a release takes microseconds; the bound only guards against a stuck thread.
    for (int i = 0; i < 200; i++) {
        {
            std::lock_guard<std::mutex> lock(g_leaseMutex);
            if (g_leasesReleasing == 0) return true;
        }
        usleep(1000);
    }
    return false;
}

// MARK: - Session (one StartVideoExport)

/// The handler of one export. Status callbacks run on the UI thread and go to the controller; frames
/// run on CEF's capture thread and go straight to the delegate.
class VJDeckVideoExportSession : public CefVideoExportHandler {
public:
    VJDeckVideoExportSession(NSUUID *tabID,
                             __weak id<VJDeckCEFTabDelegate> delegate,
                             CefRefPtr<VJDeckVideoExportController> controller)
        : tab_id_(tabID), delegate_(delegate), controller_(controller) {}

    /// Stops forwarding frames now (frames may still arrive until the final status).
    void Detach() { accepting_.store(false); }

    /// Frames with new content (a buffer other than the previous frame's) since the export started,
    /// read by the stall check. Neither the first frame (the current picture, captured at start) nor
    /// the capturer's resurrected last frame (a refresh answered without new content) counts.
    uint64_t NewFramesSeen() const { return new_frames_seen_.load(std::memory_order_relaxed); }

    bool counted = false; // UI thread: counted in g_liveVideoExports until its final status

    void OnVideoExportStatus(CefRefPtr<CefVideoExport> video_export,
                             cef_video_export_status_t status,
                             const CefSize &natural_size) override {
        os_log(ExportLog(), "status %{public}s %dx%d", StatusName(status), natural_size.width,
               natural_size.height);
        if (IsFinalStatus(status)) {
            Detach();
            if (counted) {
                counted = false;
                g_liveVideoExports.fetch_sub(1);
            }
        }
        // The controller is released with the final status: the handler then holds nothing.
        CefRefPtr<VJDeckVideoExportController> controller = controller_;
        if (IsFinalStatus(status)) controller_ = nullptr;
        if (controller) controller->HandleStatus(this, status, natural_size);
    }

    void OnVideoFrame(CefRefPtr<CefVideoExport> video_export,
                      const CefAcceleratedPaintInfo &info,
                      CefRefPtr<CefVideoFrameLease> frame) override {
        if (!accepting_.load()) return;
        IOSurfaceRef surface = reinterpret_cast<IOSurfaceRef>(info.shared_texture_io_surface);
        // The format says BGRA for the decoder's NV12 pictures too.
        if (!surface || info.format != CEF_COLOR_TYPE_BGRA_8888) return;
        id<VJDeckCEFTabDelegate> delegate = delegate_;
        if (!delegate) return;
        const IOSurfaceID surfaceID = IOSurfaceGetID(surface);

        // A frame that cannot reach Decks neither counts for the stall check nor becomes the buffer a
        // later resurrected frame counts as unchanged against.
        NSDictionary *attrs = @{(__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES};
        CVPixelBufferRef pixelBuffer = nullptr;
        if (CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, (__bridge CFDictionaryRef)attrs,
                                             &pixelBuffer) != kCVReturnSuccess || !pixelBuffer) {
            return;
        }
        if (last_surface_id_ != 0 && surfaceID != last_surface_id_) {
            new_frames_seen_.fetch_add(1, std::memory_order_relaxed);
        }
        last_surface_id_ = surfaceID;
        const OSType format = CVPixelBufferGetPixelFormatType(pixelBuffer);
        if (format != last_format_) {
            last_format_ = format;
            os_log(ExportLog(), "frames are %{public}s %zux%zu",
                   format == kCVPixelFormatType_32BGRA ? "BGRA" : "the decoder's own",
                   CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer));
        }

        VJDeckVideoFrameLeaseBox *box = [[VJDeckVideoFrameLeaseBox alloc] initWithLease:frame];
        // Key read by LeasedFrameTexture (MetalRenderer.swift): textures made from this buffer keep
        // it, and so the lease, until the GPU work reading them completed.
        CVBufferSetAttachment(pixelBuffer, CFSTR("VJDeckVideoFrameLease"), (__bridge CFTypeRef)box,
                              kCVAttachmentMode_ShouldNotPropagate);
        box = nil;

        [delegate cefTab:tab_id_
            didReceiveExportedVideoFrame:pixelBuffer
                        captureTimestamp:(int64_t)info.extra.timestamp];
        CVPixelBufferRelease(pixelBuffer);

        if (StatsEnabled()) LogStats(frame->GetCaptureCounter(), info.extra.timestamp);
    }

private:
    void LogStats(int64_t counter, uint64_t timestampUs) {
        const CFTimeInterval now = CACurrentMediaTime();
        frames_since_log_++;
        // Arrival minus capture timestamp: its spread is the delivery jitter.
        offsets_.push_back(now - timestampUs / 1e6);
        if (stats_start_ == 0) {
            stats_start_ = now;
            first_counter_ = counter;
            return;
        }
        if (now - stats_start_ < 5.0) return;
        std::sort(offsets_.begin(), offsets_.end());
        const double lo = offsets_.front();
        auto pct = [&](double q) { return (offsets_[(size_t)(q * (offsets_.size() - 1))] - lo) * 1000; };
        size_t leases = 0, leasesMax = 0;
        {
            std::lock_guard<std::mutex> lock(g_leaseMutex);
            leases = g_leaseBoxes.size();
            leasesMax = g_leaseBoxesMax;
            g_leaseBoxesMax = leases;
        }
        os_log(ExportLog(), "frames %.1f/s capture counter +%lld, delivery jitter p50 %.2f p90 %.2f p99 %.2f max %.2f ms, "
                            "leases held %zu (max %zu)",
               frames_since_log_ / (now - stats_start_), (long long)(counter - first_counter_), pct(0.5), pct(0.9),
               pct(0.99), pct(1.0), leases, leasesMax);
        offsets_.clear();
        stats_start_ = now;
        first_counter_ = counter;
        frames_since_log_ = 0;
    }

    NSUUID *tab_id_;
    __weak id<VJDeckCEFTabDelegate> delegate_;
    CefRefPtr<VJDeckVideoExportController> controller_; // UI thread
    std::atomic<bool> accepting_{true};
    std::atomic<uint64_t> new_frames_seen_{0};
    // Capture thread only.
    IOSurfaceID last_surface_id_ = 0;
    OSType last_format_ = 0;
    CFTimeInterval stats_start_ = 0;
    int64_t first_counter_ = 0;
    int frames_since_log_ = 0;
    std::vector<double> offsets_;

    IMPLEMENT_REFCOUNTING(VJDeckVideoExportSession);
};

// MARK: - Controller

namespace {
/// Attempt counters stop growing here; the policy's delays reached their maximum long before.
constexpr int kMaxCountedAttempts = 1000;
} // namespace

VJDeckVideoExportController::VJDeckVideoExportController(NSUUID *tabID,
                                                         __weak id<VJDeckCEFTabDelegate> delegate)
    : tab_id_(tabID), delegate_(delegate) {}

VJDeckVideoExportController::~VJDeckVideoExportController() = default;

void VJDeckVideoExportController::HandleTrackerReport(CefRefPtr<CefBrowser> browser,
                                                      bool hasTarget,
                                                      int64_t token,
                                                      bool refresh,
                                                      bool advancing) {
    if (browser) browser_ = browser;
    const bool wasAdvancing = advancing_;
    advancing_ = hasTarget && advancing;
    if (!hasTarget) {
        if (wants_target_ || session_) os_log(ExportLog(), "tracker: no target");
        wants_target_ = false;
        token_ = token;
        StopSession();
        return;
    }
    const bool newToken = token != token_;
    wants_target_ = true;
    token_ = token;
    if (newToken) {
        retarget_attempts_ = 0;
        stall_restarts_ = 0;
    }
    // Without demand only the target is noted; SetDemand(true) starts the export.
    if (!demanded_) return;
    if (!session_) {
        // A new export waiting for its delay starts early only for new media, which may work where
        // the old did not; other reports (a refresh, a pause) leave the delay alone.
        if (!restart_pending_ || newToken) Start();
    } else if (newToken) {
        retry_generation_++;
        // The old media's stall window ends here: the new media is watched from its STARTED on. A
        // tick before that would restart the export the Retarget is still resolving.
        streaming_ = false;
        stall_generation_++;
        export_->Retarget(kExportTargetExpression);
    } else if (refresh && streaming_) {
        os_log(ExportLog(), "refresh requested");
        export_->RequestRefresh();
    }
    if (advancing_ != wasAdvancing) RestartStallCheck();
}

void VJDeckVideoExportController::SetDemand(bool demanded) {
    if (demanded_ == demanded) return;
    demanded_ = demanded;
    if (!demanded) {
        if (session_) os_log(ExportLog(), "tab not shown anywhere: export stopped");
        // Keeps the tracker's target and token for when the tab is shown again.
        StopSession();
        return;
    }
    if (wants_target_ && !session_) Start();
}

void VJDeckVideoExportController::Reset(bool forgetBrowser) {
    if (forgetBrowser) browser_ = nullptr;
    wants_target_ = false;
    advancing_ = false;
    token_ = -1;
    retarget_attempts_ = 0;
    restart_attempts_ = 0;
    stall_restarts_ = 0;
    StopSession();
}

void VJDeckVideoExportController::Start() {
    restart_pending_ = false;
    if (!browser_ || !browser_->GetHost() || g_cefShuttingDown.load()) return;
    CefRefPtr<CefFrame> frame = browser_->GetMainFrame();
    if (!frame) return;
    retry_generation_++;
    CefVideoExportSettings settings;
    // Frames above 4K are scaled down, the same cap as the Canvas mirror's (the tracker's MAX_W ×
    // MAX_H). The tracker still reports the video's own size, shown as Native.
    settings.max_width = 3840;
    settings.max_height = 2160;
    settings.min_frame_interval_us = 0;
    settings.keep_painting_when_hidden = 1;
    // Also keeps a video the page does not draw (display:none and the like) exporting.
    settings.keep_submitting_when_offscreen = 1;
    // Takes the decoder's own NV12 picture without a copy when the video is 8-bit BT.709 as is.
    settings.allow_decoded_pictures = 1;
    CefRefPtr<VJDeckVideoExportSession> session = new VJDeckVideoExportSession(tab_id_, delegate_, this);
    CefRefPtr<CefVideoExport> videoExport =
        browser_->GetHost()->StartVideoExport(frame, kExportTargetExpression, settings, session.get());
    if (!videoExport) {
        os_log(ExportLog(), "StartVideoExport returned null");
        ScheduleRestart();
        return;
    }
    session->counted = true;
    g_liveVideoExports.fetch_add(1);
    session_ = session;
    export_ = videoExport;
    os_log(ExportLog(), "export started (token %lld)", (long long)token_);
}

void VJDeckVideoExportController::StopSession() {
    retry_generation_++;
    stall_generation_++;
    restart_pending_ = false;
    streaming_ = false;
    if (session_) session_->Detach();
    if (export_) export_->Stop();
    session_ = nullptr;
    export_ = nullptr;
}

void VJDeckVideoExportController::HandleStatus(VJDeckVideoExportSession *session,
                                               cef_video_export_status_t status,
                                               const CefSize &naturalSize) {
    if (session != session_.get()) return; // a stopped or replaced export finishing
    switch (status) {
        case CEF_VIDEO_EXPORT_STATUS_STARTED:
            retry_generation_++; // a pending Retarget is no longer needed
            streaming_ = true;
            RestartStallCheck();
            return;
        case CEF_VIDEO_EXPORT_STATUS_NOT_A_VIDEO:
        case CEF_VIDEO_EXPORT_STATUS_NO_SURFACE:
        case CEF_VIDEO_EXPORT_STATUS_INVALID_TARGET:
            // Paused until a Retarget succeeds (a video without its compositor surface yet gets one
            // once its metadata loads). Decks keep the last frame meanwhile.
            streaming_ = false;
            stall_generation_++;
            ScheduleRetarget();
            return;
        default:
            break;
    }
    // Finished: FRAME_GONE, CAPTURE_FAILED (STOPPED comes only after Stop(), whose session is no
    // longer the current one). Decks keep the last frame until a new export delivers.
    streaming_ = false;
    stall_generation_++;
    session_ = nullptr;
    export_ = nullptr;
    if (wants_target_ && demanded_) ScheduleRestart();
}

void VJDeckVideoExportController::ScheduleRetarget() {
    if (!wants_target_) return;
    const double delay = VJDeckVideoExportRetargetDelay(retarget_attempts_);
    // One pending Retarget at a time: a later paused status replaces the earlier one's, which would
    // otherwise keep a second chain of Retargets (and statuses) going.
    const uint64_t generation = ++retry_generation_;
    CefRefPtr<VJDeckVideoExportController> self(this);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->retry_generation_ != generation || !self->wants_target_ || !self->demanded_ || !self->export_ ||
            g_cefShuttingDown.load()) {
            return;
        }
        // Counted when it runs: a replaced or dropped Retarget does not move the policy's delay on.
        if (self->retarget_attempts_ < kMaxCountedAttempts) self->retarget_attempts_++;
        self->export_->Retarget(kExportTargetExpression);
    });
}

void VJDeckVideoExportController::ScheduleRestart() {
    const double delay = VJDeckVideoExportRestartDelay(restart_attempts_);
    if (restart_attempts_ < kMaxCountedAttempts) restart_attempts_++;
    restart_pending_ = true;
    const uint64_t generation = ++retry_generation_;
    os_log(ExportLog(), "new export in %.1f s", delay);
    CefRefPtr<VJDeckVideoExportController> self(this);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->retry_generation_ != generation) return;
        self->restart_pending_ = false;
        if (!self->wants_target_ || !self->demanded_ || self->session_ || g_cefShuttingDown.load()) return;
        self->Start();
    });
}

void VJDeckVideoExportController::RestartStallCheck() {
    const uint64_t generation = ++stall_generation_;
    if (!session_ || !demanded_ || !advancing_ || !streaming_) return;
    stall_frames_ = session_->NewFramesSeen();
    ScheduleStallCheck(generation);
}

void VJDeckVideoExportController::ScheduleStallCheck(uint64_t generation) {
    const double window = VJDeckVideoExportStallWindow(stall_restarts_);
    CefRefPtr<VJDeckVideoExportController> self(this);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(window * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        self->StallCheckTick(generation);
    });
}

void VJDeckVideoExportController::StallCheckTick(uint64_t generation) {
    if (generation != stall_generation_ || g_cefShuttingDown.load()) return;
    if (!session_ || !export_ || !demanded_ || !advancing_ || !streaming_) return;
    const uint64_t seen = session_->NewFramesSeen();
    const uint64_t delta = seen - stall_frames_;
    stall_frames_ = seen;
    switch (VJDeckVideoExportStallVerdictFor(delta)) {
        case VJDeckVideoExportStallVerdictStalled: {
            // Known causes (a video the page does not draw, an iframe) export by themselves; this is
            // for unknown ones, so it is logged. Decks keep the last frame meanwhile.
            os_log(ExportLog(), "stall: no new frames for %.0f s while playing, restarting the export",
                   VJDeckVideoExportStallWindow(stall_restarts_));
            if (stall_restarts_ < kMaxCountedAttempts) stall_restarts_++;
            StopSession();
            Start();
            return;
        }
        case VJDeckVideoExportStallVerdictFlowing:
            stall_restarts_ = 0;
            restart_attempts_ = 0;
            retarget_attempts_ = 0;
            break;
        case VJDeckVideoExportStallVerdictSlow:
            break;
    }
    ScheduleStallCheck(generation);
}

} // namespace vjdeck::cef

#endif
