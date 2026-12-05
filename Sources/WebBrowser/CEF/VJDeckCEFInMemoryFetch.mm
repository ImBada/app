#import "VJDeckCEFInMemoryFetch.h"
#import "VJDeckCookieScope.h"

using namespace vjdeck::cef;

namespace {

static int EffectivePortForURL(NSURL *url) {
    if (!url) return -1;
    if (url.port != nil) {
        return url.port.intValue;
    }
    NSString *scheme = url.scheme.lowercaseString;
    if ([scheme isEqualToString:@"http"]) return 80;
    if ([scheme isEqualToString:@"https"]) return 443;
    return -1;
}

static bool HasSameOrigin(NSString *lhs, NSString *rhs) {
    if (lhs.length == 0 || rhs.length == 0) return false;
    NSURL *lhsURL = [NSURL URLWithString:lhs];
    NSURL *rhsURL = [NSURL URLWithString:rhs];
    if (!lhsURL || !rhsURL) return false;
    NSString *lhsScheme = lhsURL.scheme.lowercaseString;
    NSString *rhsScheme = rhsURL.scheme.lowercaseString;
    NSString *lhsHost = lhsURL.host.lowercaseString;
    NSString *rhsHost = rhsURL.host.lowercaseString;
    if (lhsScheme.length == 0 || rhsScheme.length == 0 || lhsHost.length == 0 || rhsHost.length == 0) {
        return false;
    }
    const int lhsPort = EffectivePortForURL(lhsURL);
    const int rhsPort = EffectivePortForURL(rhsURL);
    if (lhsPort < 0 || rhsPort < 0) return false;
    return [lhsScheme isEqualToString:rhsScheme] &&
           [lhsHost isEqualToString:rhsHost] &&
           lhsPort == rhsPort;
}

static bool IsRedirectStatusCode(int statusCode) {
    return statusCode == 301 || statusCode == 302 || statusCode == 303 ||
           statusCode == 307 || statusCode == 308;
}

/// Read-only cookie collector for same-site in-memory fetches. When `pageHost` is non-empty, only
/// domain cookies that also cover the page host are kept (see `VJDeckCookieScope`), so a request to
/// a sibling host (e.g. a CDN key server) gets the site's shared session cookies but never cookies
/// scoped to that host alone. CEF runs Visit() on the UI thread
/// and may skip Visit() altogether when 0 cookies match; the destructor always runs once visiting
/// ends, guaranteeing exactly one delivery back onto TID_IO (or an abort signal if CEF is shutting down).
class VJDeckCookieCollector : public CefCookieVisitor {
public:
    VJDeckCookieCollector(bool isHTTPS,
                          NSString *pageHost,
                          std::function<void(const std::string &, bool)> onComplete)
        : is_https_(isHTTPS), page_host_([pageHost copy]), on_complete_(std::move(onComplete)) {}

    ~VJDeckCookieCollector() override {
        DeliverOnce();
    }

    bool Visit(const CefCookie &cookie,
               int count,
               int total,
               bool &deleteCookie) override {
        deleteCookie = false;
        const bool skipSecure = cookie.secure && !is_https_;
        const bool expired = cookie.has_expires && cookie.expires.val <= CefBaseTime::Now().val;
        if (!skipSecure && !expired && IsInPageScope(cookie)) {
            std::string name = CefString(&cookie.name).ToString();
            std::string value = CefString(&cookie.value).ToString();
            auto hasControl = [](const std::string &s) {
                return s.find_first_of("\r\n\0", 0, 3) != std::string::npos;
            };
            if (!name.empty() && !hasControl(name) && !hasControl(value)) {
                if (!cookie_header_.empty()) cookie_header_.append("; ");
                cookie_header_.append(name);
                cookie_header_.push_back('=');
                cookie_header_.append(value);
            }
        }
        if (count + 1 >= total) {
            DeliverOnce();
        }
        return true;
    }

private:
    bool IsInPageScope(const CefCookie &cookie) const {
        if (page_host_.length == 0) return true;
        @autoreleasepool {
            std::string domain = CefString(&cookie.domain).ToString();
            NSString *domainNS = [NSString stringWithUTF8String:domain.c_str()];
            return domainNS && [VJDeckCookieScope cookieDomain:domainNS coversPageHost:page_host_];
        }
    }

    void DeliverOnce() {
        if (delivered_.exchange(true)) return;
        auto cb = std::make_shared<std::function<void(const std::string &, bool)>>(std::move(on_complete_));
        on_complete_ = nullptr;
        std::string header = std::move(cookie_header_);
        if (!cb || !(*cb)) return;
        if (!PostToCEFIOThread([cb, header = std::move(header)]() {
                (*cb)(header, true);
            })) {
            (*cb)(std::string(), false);
        }
    }

    bool is_https_ = false;
    NSString *page_host_ = nil;
    std::string cookie_header_;
    std::atomic<bool> delivered_{false};
    std::function<void(const std::string &, bool)> on_complete_;

    IMPLEMENT_REFCOUNTING(VJDeckCookieCollector);
};

} // namespace

namespace vjdeck::cef {

void VJDeckInMemoryFetchClient::StartOnIO(CefRefPtr<CefRequestContext> context) {
    if (cancelled_.load() || finished_flag_.load()) {
        buffer_ = nil;
        Finish(nil, 0, nil, current_url_, nil, -1);
        return;
    }
    request_context_ = context;
    if (timeout_seconds_ > 0 && !timeout_scheduled_) {
        timeout_scheduled_ = true;
        const int64_t delayMs = static_cast<int64_t>(timeout_seconds_ * 1000.0);
        if (delayMs > 0) {
            CefRefPtr<VJDeckInMemoryFetchClient> self(this);
            CefPostDelayedTask(TID_IO, new VJDeckClosureTask([self]() {
                self->OnTimeoutOnIO();
            }), delayMs);
        }
    }
    BeginHopOnIO();
}

void VJDeckInMemoryFetchClient::Cancel() {
    cancelled_.store(true);
    CefRefPtr<VJDeckInMemoryFetchClient> self(this);
    // Report completion only after the IO thread has torn the request down, so the Swift caller
    // never resumes while Chromium is still receiving bytes for this fetch.
    if (!PostToCEFIOThread([self]() {
            @autoreleasepool {
                self->buffer_ = nil;
                self->request_context_ = nullptr;
                if (self->url_request_) {
                    self->url_request_->Cancel();
                    self->url_request_ = nullptr;
                }
                self->Finish(nil, 0, nil, nil, nil, self->expected_total_.load());
            }
        })) {
        // IO thread no longer accepts tasks (CEF shutting down): nothing is in flight on it, so
        // finish now; buffer_ is released on destruction.
        Finish(nil, 0, nil, nil, nil, expected_total_.load());
    }
}

void VJDeckInMemoryFetchClient::OnRequestComplete(CefRefPtr<CefURLRequest> request) {
    @autoreleasepool {
        url_request_ = nullptr;
        if (cancelled_.load() || finished_flag_.load()) {
            buffer_ = nil;
            request_context_ = nullptr;
            Finish(nil, 0, nil, current_url_, nil, expected_total_.load());
            return;
        }

        CefRefPtr<CefResponse> response = request ? request->GetResponse() : nullptr;
        const int statusCode = response ? response->GetStatus() : 0;
        NSString *mimeType = nil;
        NSString *contentRange = nil;
        int64_t total = expected_total_.load();

        if (response) {
            std::string mimeStr = response->GetMimeType().ToString();
            if (!mimeStr.empty()) mimeType = [NSString stringWithUTF8String:mimeStr.c_str()];

            if (IsRedirectStatusCode(statusCode) && !overflowed_.load()) {
                std::string locationStr = response->GetHeaderByName("Location").ToString();
                if (!locationStr.empty()) {
                    if (FollowRedirectOnIO(locationStr)) {
                        return;
                    }
                    buffer_ = nil;
                    request_context_ = nullptr;
                    Finish(nil, statusCode, mimeType, current_url_, nil, -1);
                    return;
                }
            }

            if (total < 0) {
                CefString cl = response->GetHeaderByName("Content-Length");
                if (!cl.empty()) {
                    const int64_t parsed = strtoll(cl.ToString().c_str(), nullptr, 10);
                    if (parsed >= 0) total = parsed;
                }
            }
            CefString cr = response->GetHeaderByName("Content-Range");
            if (!cr.empty()) {
                const std::string crStr = cr.ToString();
                contentRange = [NSString stringWithUTF8String:crStr.c_str()];
                const size_t slash = crStr.find('/');
                if (slash != std::string::npos && slash + 1 < crStr.size()) {
                    const int64_t parsedTotal = strtoll(crStr.c_str() + slash + 1, nullptr, 10);
                    if (parsedTotal > 0) total = parsedTotal;
                }
            }
        }

        const bool ok = request &&
                        request->GetRequestStatus() == UR_SUCCESS &&
                        (statusCode == 200 || statusCode == 206) &&
                        !cancelled_.load() &&
                        !overflowed_.load();
        NSData *resultData = ok ? [buffer_ copy] : nil;
        NSString *finalURL = current_url_;
        buffer_ = nil;
        request_context_ = nullptr;
        Finish(resultData, statusCode, mimeType, finalURL, contentRange, total);
    }
}

void VJDeckInMemoryFetchClient::OnDownloadProgress(CefRefPtr<CefURLRequest> request, int64_t current, int64_t total) {
    CefRefPtr<CefResponse> response = request ? request->GetResponse() : nullptr;
    if (response && IsRedirectStatusCode(response->GetStatus())) return;
    if (total > 0) {
        expected_total_.store(total);
        if (static_cast<uint64_t>(total) > max_bytes_) {
            overflowed_.store(true);
            if (request) request->Cancel();
        }
    }
}

void VJDeckInMemoryFetchClient::OnDownloadData(CefRefPtr<CefURLRequest> request, const void *data, size_t data_length) {
    if (cancelled_.load() || overflowed_.load() || !data || data_length == 0) return;
    CefRefPtr<CefResponse> response = request ? request->GetResponse() : nullptr;
    if (response && IsRedirectStatusCode(response->GetStatus())) return;
    if (!buffer_) return;
    if (buffer_.length + data_length > max_bytes_) {
        overflowed_.store(true);
        buffer_ = nil;
        if (request) request->Cancel();
        return;
    }
    [buffer_ appendBytes:data length:data_length];
}

bool VJDeckInMemoryFetchClient::GetAuthCredentials(bool isProxy,
                                                   const CefString &host,
                                                   int port,
                                                   const CefString &realm,
                                                   const CefString &scheme,
                                                   CefRefPtr<CefAuthCallback> callback) {
    return false;
}

NSDictionary<NSString *, NSString *> *VJDeckInMemoryFetchClient::SanitizeInitialHeaders(
    NSDictionary<NSString *, NSString *> * _Nullable headers) {
    NSMutableDictionary<NSString *, NSString *> *result = [NSMutableDictionary dictionary];
    for (NSString *key in headers) {
        NSString *val = headers[key];
        if (![key isKindOfClass:[NSString class]] || ![val isKindOfClass:[NSString class]]) continue;
        if ([key caseInsensitiveCompare:@"Cookie"] == NSOrderedSame) continue;
        result[key] = val;
    }
    return [result copy];
}

NSDictionary<NSString *, NSString *> *VJDeckInMemoryFetchClient::StripCredentialHeaders(
    NSDictionary<NSString *, NSString *> * _Nullable headers) {
    NSMutableDictionary<NSString *, NSString *> *result = [NSMutableDictionary dictionary];
    for (NSString *key in headers) {
        NSString *val = headers[key];
        if (![key isKindOfClass:[NSString class]] || ![val isKindOfClass:[NSString class]]) continue;
        if ([key caseInsensitiveCompare:@"Cookie"] == NSOrderedSame ||
            [key caseInsensitiveCompare:@"Authorization"] == NSOrderedSame ||
            [key caseInsensitiveCompare:@"Origin"] == NSOrderedSame) {
            continue;
        }
        result[key] = val;
    }
    return [result copy];
}

void VJDeckInMemoryFetchClient::OnTimeoutOnIO() {
    if (finished_flag_.load() || cancelled_.load()) return;
    cancelled_.store(true);
    @autoreleasepool {
        buffer_ = nil;
        request_context_ = nullptr;
        if (url_request_) {
            url_request_->Cancel();
            url_request_ = nullptr;
        }
    }
    Finish(nil, 0, nil, current_url_, nil, expected_total_.load());
}

void VJDeckInMemoryFetchClient::BeginHopOnIO() {
    @autoreleasepool {
        if (cancelled_.load() || finished_flag_.load() || current_url_.length == 0) {
            buffer_ = nil;
            request_context_ = nullptr;
            Finish(nil, 0, nil, current_url_, nil, -1);
            return;
        }

        const VJDeckCookieScopeMode scope =
            [VJDeckCookieScope modeForTargetURL:current_url_ pageOriginURL:page_origin_url_];
        NSString *pageHost = scope == VJDeckCookieScopeModePageDomainCookies
            ? [NSURL URLWithString:page_origin_url_].host
            : nil;
        if (scope == VJDeckCookieScopeModeAll ||
            (scope == VJDeckCookieScopeModePageDomainCookies && pageHost.length > 0)) {
            // Same origin: every cookie for the URL. Same scheme, other host: only the site's
            // domain cookies that also cover the page host (e.g. `.nicovideo.jp` for a key on
            // `delivery.domand.nicovideo.jp`), never cookies scoped to the other host alone.
            // Read from the tab's own cookie jar (falls back to the global one).
            CefRefPtr<CefCookieManager> cookieManager =
                request_context_ ? request_context_->GetCookieManager(nullptr) : nullptr;
            if (!cookieManager) {
                cookieManager = CefCookieManager::GetGlobalManager(nullptr);
            }
            if (cookieManager) {
                NSURL *parsed = [NSURL URLWithString:current_url_];
                const bool isHTTPS = [parsed.scheme.lowercaseString isEqualToString:@"https"];
                CefRefPtr<VJDeckInMemoryFetchClient> self(this);
                CefRefPtr<VJDeckCookieCollector> visitor = new VJDeckCookieCollector(
                    isHTTPS,
                    pageHost,
                    [self](const std::string &cookieHeader, bool onIOThread) {
                        if (!onIOThread) {
                            self->cancelled_.store(true);
                            self->Finish(nil, 0, nil, nil, nil, -1);
                            return;
                        }
                        self->LaunchRequestOnIO(cookieHeader);
                    });
                cookieManager->VisitUrlCookies([current_url_ UTF8String], true, visitor);
                return;
            }
        }

        LaunchRequestOnIO(std::string());
    }
}

void VJDeckInMemoryFetchClient::LaunchRequestOnIO(const std::string &cookieHeader) {
    @autoreleasepool {
        if (cancelled_.load() || finished_flag_.load() || current_url_.length == 0) {
            buffer_ = nil;
            request_context_ = nullptr;
            Finish(nil, 0, nil, current_url_, nil, -1);
            return;
        }

        CefRefPtr<CefRequest> request = CefRequest::Create();
        request->SetURL([current_url_ UTF8String]);
        request->SetMethod("GET");
        // Never set UR_FLAG_ALLOW_STORED_CREDENTIALS: prevents Set-Cookie persistence into the
        // permanent Chromium profile and blocks automatic cross-origin SameSite cookie attachment.
        request->SetFlags(UR_FLAG_DISABLE_CACHE | UR_FLAG_STOP_ON_REDIRECT | UR_FLAG_NO_RETRY_ON_5XX);

        CefRequest::HeaderMap headerMap;
        for (NSString *key in current_headers_) {
            NSString *val = current_headers_[key];
            if (![key isKindOfClass:[NSString class]] || ![val isKindOfClass:[NSString class]]) continue;
            if ([key caseInsensitiveCompare:@"Cookie"] == NSOrderedSame) continue;
            if ([key caseInsensitiveCompare:@"Referer"] == NSOrderedSame) {
                request->SetReferrer([val UTF8String], REFERRER_POLICY_DEFAULT);
                continue;
            }
            headerMap.insert(std::make_pair(CefString([key UTF8String]), CefString([val UTF8String])));
        }
        if (!cookieHeader.empty()) {
            headerMap.insert(std::make_pair(CefString("Cookie"), CefString(cookieHeader)));
        }
        if (!headerMap.empty()) {
            request->SetHeaderMap(headerMap);
        }

        url_request_ = CefURLRequest::Create(request, this, request_context_);
        if (!url_request_) {
            buffer_ = nil;
            request_context_ = nullptr;
            Finish(nil, 0, nil, current_url_, nil, -1);
        }
    }
}

bool VJDeckInMemoryFetchClient::FollowRedirectOnIO(const std::string &locationStr) {
    if (redirect_count_ >= kMaxRedirects) return false;
    NSString *locationNS = [NSString stringWithUTF8String:locationStr.c_str()];
    NSURL *baseURL = current_url_ ? [NSURL URLWithString:current_url_] : nil;
    NSURL *resolved = (locationNS.length > 0 && baseURL)
        ? [NSURL URLWithString:locationNS relativeToURL:baseURL].absoluteURL
        : nil;
    NSString *nextScheme = resolved.scheme.lowercaseString;
    NSString *nextURL = resolved.absoluteString;
    if (!resolved || nextURL.length == 0 ||
        !([nextScheme isEqualToString:@"http"] || [nextScheme isEqualToString:@"https"])) {
        return false;
    }

    redirect_count_++;
    current_url_ = [nextURL copy];
    if (!HasSameOrigin(current_url_, page_origin_url_)) {
        current_headers_ = StripCredentialHeaders(current_headers_);
    }
    buffer_ = [NSMutableData data];
    expected_total_.store(-1);
    BeginHopOnIO();
    return true;
}

void VJDeckInMemoryFetchClient::Finish(NSData *data,
                                       NSInteger statusCode,
                                       NSString *mimeType,
                                       NSString *finalURL,
                                       NSString *contentRange,
                                       int64_t expectedTotal) {
    CompletionBlock completion = nil;
    std::function<void()> onDone;
    {
        std::lock_guard<std::mutex> lock(finish_mutex_);
        if (finished_) return;
        finished_ = true;
        finished_flag_.store(true);
        completion = completion_;
        completion_ = nil;
        onDone = std::move(on_done_);
    }
    if (onDone) onDone();
    if (completion) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            completion(data, statusCode, mimeType, finalURL, contentRange, expectedTotal);
        });
    }
}

} // namespace vjdeck::cef
