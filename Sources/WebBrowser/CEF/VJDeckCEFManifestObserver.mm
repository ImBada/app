// The Web Browser is Apple silicon only (WebBrowserFeature): an Intel build leaves CEF out.
#if defined(__arm64__)

#import "VJDeckCEFInternal.h"

#include <cctype>

using namespace vjdeck::cef;

// MARK: - Passive Media Manifest Observer (HLS .m3u8 / DASH .mpd / Bilibili play-info JSON)

namespace {

static std::string ToLowerASCII(std::string value) {
    std::transform(value.begin(), value.end(), value.begin(), [](unsigned char c) {
        return static_cast<char>(std::tolower(c));
    });
    return value;
}

static bool StringEndsWith(const std::string &str, const std::string &suffix) {
    return str.size() >= suffix.size() &&
           str.compare(str.size() - suffix.size(), suffix.size(), suffix) == 0;
}

static bool IsManifestResponse(const std::string &rawURL, const std::string &rawMime) {
    const std::string mime = ToLowerASCII(rawMime);
    if (mime == "application/vnd.apple.mpegurl" ||
        mime == "application/x-mpegurl" ||
        mime == "audio/mpegurl" ||
        mime == "audio/x-mpegurl" ||
        mime == "application/mpegurl" ||
        mime == "application/dash+xml") {
        return true;
    }

    // Strip query & fragment to inspect path extension.
    std::string path = rawURL;
    const size_t q = path.find_first_of("?#");
    if (q != std::string::npos) path.resize(q);
    path = ToLowerASCII(path);

    if (StringEndsWith(path, ".m3u8") || StringEndsWith(path, ".mpd")) {
        if (mime.empty() || mime.rfind("text/", 0) == 0 || mime.rfind("application/", 0) == 0 ||
            mime.rfind("audio/", 0) == 0) {
            return true;
        }
    }
    return false;
}

/// Bilibili's player lists its DASH streams in JSON from `https://api.bilibili.com/.../playurl`
/// (`x/player/wbi/playurl`, `pgc/player/web/playurl`, ...) instead of an MPD.
static bool IsBilibiliPlayInfoResponse(const std::string &rawURL, const std::string &rawMime) {
    static const std::string kPrefix = "https://api.bilibili.com/";
    const std::string url = ToLowerASCII(rawURL);
    if (url.compare(0, kPrefix.size(), kPrefix) != 0) return false;
    std::string path = url.substr(kPrefix.size() - 1);
    const size_t q = path.find_first_of("?#");
    if (q != std::string::npos) path.resize(q);
    if (path.find("/playurl") == std::string::npos) return false;

    const std::string mime = ToLowerASCII(rawMime);
    return mime.empty() || mime.find("json") != std::string::npos || mime == "text/plain";
}

enum class CaptureKind { kManifest, kBilibiliPlayInfo };

static NSDictionary<NSString *, NSString *> *ExtractSafeReplayHeaders(CefRefPtr<CefRequest> request) {
    NSDictionary<NSString *, NSString *> *result = nil;
    @autoreleasepool {
        NSMutableDictionary<NSString *, NSString *> *dict = [NSMutableDictionary dictionary];
        CefRequest::HeaderMap headers;
        request->GetHeaderMap(headers);
        for (const auto &entry : headers) {
            if (HeaderNameEquals(entry.first, "Referer") ||
                HeaderNameEquals(entry.first, "Origin") ||
                HeaderNameEquals(entry.first, "Authorization") ||
                HeaderNameEquals(entry.first, "Accept-Language")) {
                NSString *key = [NSString stringWithUTF8String:entry.first.ToString().c_str()];
                NSString *val = [NSString stringWithUTF8String:entry.second.ToString().c_str()];
                if (key && val) dict[key] = val;
            }
        }
        if (!dict[@"Referer"] && !dict[@"referer"]) {
            std::string ref = request->GetReferrerURL().ToString();
            if (!ref.empty()) {
                NSString *refNS = [NSString stringWithUTF8String:ref.c_str()];
                if (refNS) dict[@"Referer"] = refNS;
            }
        }
        result = [dict copy];
    }
    return result;
}

class VJDeckManifestCaptureFilter : public CefResponseFilter {
public:
    static constexpr size_t kMaxManifestBytes = 2 * 1024 * 1024;

    bool InitFilter() override { return true; }

    FilterStatus Filter(void *data_in,
                        size_t data_in_size,
                        size_t &data_in_read,
                        void *data_out,
                        size_t data_out_size,
                        size_t &data_out_written) override {
        if (data_in_size == 0) {
            data_in_read = 0;
            data_out_written = 0;
            return RESPONSE_FILTER_DONE;
        }
        const size_t toCopy = std::min(data_in_size, data_out_size);
        if (toCopy > 0 && data_in && data_out) {
            memcpy(data_out, data_in, toCopy);
            if (!overflowed_) {
                if (buffer_.size() + toCopy <= kMaxManifestBytes) {
                    buffer_.append(static_cast<const char *>(data_in), toCopy);
                } else {
                    overflowed_ = true;
                    buffer_.clear();
                    buffer_.shrink_to_fit();
                }
            }
        }
        data_in_read = toCopy;
        data_out_written = toCopy;
        return (toCopy < data_in_size) ? RESPONSE_FILTER_NEED_MORE_DATA : RESPONSE_FILTER_DONE;
    }

    bool overflowed() const { return overflowed_; }
    const std::string &buffer() const { return buffer_; }

private:
    std::string buffer_;
    bool overflowed_ = false;

    IMPLEMENT_REFCOUNTING(VJDeckManifestCaptureFilter);
};

class VJDeckMediaObserverRequestHandler : public CefResourceRequestHandler {
public:
    VJDeckMediaObserverRequestHandler(NSUUID *tabID,
                                      __weak id<VJDeckCEFTabDelegate> delegate,
                                      std::shared_ptr<std::atomic<uint64_t>> navGeneration,
                                      uint64_t capturedGen)
        : tab_id_(tabID),
          delegate_(delegate),
          nav_generation_(std::move(navGeneration)),
          captured_gen_(capturedGen) {}

    CefRefPtr<CefResponseFilter> GetResourceResponseFilter(CefRefPtr<CefBrowser> browser,
                                                           CefRefPtr<CefFrame> frame,
                                                           CefRefPtr<CefRequest> request,
                                                           CefRefPtr<CefResponse> response) override {
        @autoreleasepool {
            if (!request || !response || !nav_generation_) return nullptr;
            const int status = response->GetStatus();
            if (status != 200) return nullptr;

            const std::string url = StripURLFragment(request->GetURL().ToString());
            const std::string mime = response->GetMimeType().ToString();
            CaptureKind kind;
            if (IsManifestResponse(url, mime)) {
                kind = CaptureKind::kManifest;
            } else if (IsBilibiliPlayInfoResponse(url, mime)) {
                kind = CaptureKind::kBilibiliPlayInfo;
            } else {
                return nullptr;
            }

            const uint64_t currentGen = nav_generation_->load(std::memory_order_acquire);
            if (kind == CaptureKind::kBilibiliPlayInfo) {
                // Bilibili requests the next video's playurl within milliseconds of its SPA
                // pushState, so the request can reach this IO thread before OnAddressChange bumps
                // the generation on the UI thread. Play-info therefore belongs to the navigation
                // current when its response starts (a later navigation still drops it); the Swift
                // side matches the request's bvid / ep_id against the page and checks durations.
                captured_gen_ = currentGen;
            } else if (currentGen != captured_gen_) {
                return nullptr;
            }

            CefString contentLengthStr = response->GetHeaderByName("Content-Length");
            if (!contentLengthStr.empty()) {
                const int64_t len = strtoll(contentLengthStr.ToString().c_str(), nullptr, 10);
                if (len > static_cast<int64_t>(VJDeckManifestCaptureFilter::kMaxManifestBytes)) {
                    return nullptr;
                }
            }

            url_ = url;
            mime_type_ = mime;
            capture_kind_ = kind;
            headers_ = kind == CaptureKind::kManifest ? ExtractSafeReplayHeaders(request) : nil;
            filter_ = new VJDeckManifestCaptureFilter();
            return filter_;
        }
    }

    void OnResourceLoadComplete(CefRefPtr<CefBrowser> browser,
                                CefRefPtr<CefFrame> frame,
                                CefRefPtr<CefRequest> request,
                                CefRefPtr<CefResponse> response,
                                URLRequestStatus status,
                                int64_t received_content_length) override {
        @autoreleasepool {
            if (!filter_ || status != UR_SUCCESS || filter_->overflowed() || filter_->buffer().empty() ||
                !nav_generation_ || nav_generation_->load(std::memory_order_acquire) != captured_gen_) {
                filter_ = nullptr;
                headers_ = nil;
                return;
            }
            const std::string &buf = filter_->buffer();
            NSData *body = [NSData dataWithBytes:buf.data() length:buf.size()];
            NSString *nsURL = [NSString stringWithUTF8String:url_.c_str()];
            NSString *nsMime = [NSString stringWithUTF8String:mime_type_.c_str()] ?: @"";
            NSDictionary<NSString *, NSString *> *headers = headers_ ?: @{};
            filter_ = nullptr;
            headers_ = nil;
            if (!body || !nsURL) return;

            __weak id<VJDeckCEFTabDelegate> weakDel = delegate_;
            NSUUID *tid = tab_id_;
            std::shared_ptr<std::atomic<uint64_t>> navGen = nav_generation_;
            const uint64_t capturedGen = captured_gen_;
            const CaptureKind kind = capture_kind_;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!navGen || navGen->load(std::memory_order_acquire) != capturedGen) return;
                if (kind == CaptureKind::kBilibiliPlayInfo) {
                    [weakDel cefTab:tid didObserveBilibiliPlayInfo:body url:nsURL];
                } else {
                    [weakDel cefTab:tid didObserveMediaManifest:body url:nsURL mimeType:nsMime headers:headers];
                }
            });
        }
    }

private:
    NSUUID *tab_id_;
    __weak id<VJDeckCEFTabDelegate> delegate_;
    std::shared_ptr<std::atomic<uint64_t>> nav_generation_;
    uint64_t captured_gen_ = 0;
    CefRefPtr<VJDeckManifestCaptureFilter> filter_;
    std::string url_;
    std::string mime_type_;
    CaptureKind capture_kind_ = CaptureKind::kManifest;
    NSDictionary<NSString *, NSString *> *headers_ = nil;

    IMPLEMENT_REFCOUNTING(VJDeckMediaObserverRequestHandler);
};

} // namespace

CefRefPtr<CefResourceRequestHandler> vjdeck::cef::CreateMediaObserverRequestHandler(
    NSUUID *tabID,
    __weak id<VJDeckCEFTabDelegate> delegate,
    std::shared_ptr<std::atomic<uint64_t>> navGeneration,
    uint64_t capturedGen) {
    return new VJDeckMediaObserverRequestHandler(tabID, delegate, std::move(navGeneration), capturedGen);
}

#endif
