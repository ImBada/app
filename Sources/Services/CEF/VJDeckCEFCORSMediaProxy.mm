#import "VJDeckCEFInternal.h"

#include <arpa/inet.h>
#include <netdb.h>
#include <netinet/in.h>

using namespace vjdeck::cef;

// MARK: - CORS Media Proxy (untaints cross-origin <video> for the WebGL mirror)

// A cross-origin <video> loaded without `crossorigin` is opaque to the page, so the tracker's
// texImage2D throws SecurityError and the Deck mirror stays black ("CORS blocked"). Many media CDNs
// answer GET without Access-Control-Allow-Origin, so the tracker cannot simply switch the element
// to CORS mode either: that would fail the load. Instead the tracker asks for its exact media URL to
// be proxied, then reloads the element with crossOrigin="anonymous". Matching media requests are
// fetched here in the browser process without cookies (the anonymous CORS contract) and answered
// with `Access-Control-Allow-Origin: *`. Only RT_MEDIA requests for allowlisted URLs are proxied;
// fetch()/XHR and every other resource keep Chromium's normal CORS checks. Every host the proxy
// connects to (the registered URL and each redirect hop) must resolve to public addresses only.

namespace {

/// Moves the media loader's Range header aside before CEF builds its stream loader, which would
/// otherwise apply the range a second time by skipping bytes of the already-ranged upstream body.
static const char kProxiedRangeHeader[] = "X-VJDeck-Proxied-Range";

static bool IsPublicIPv4(uint32_t address) { // host byte order
    const uint32_t a = address >> 24, b = (address >> 16) & 0xff, c = (address >> 8) & 0xff;
    if (a == 0 || a == 10 || a == 127 || a >= 224) return false;  // this-network, private, loopback, multicast/reserved
    if (a == 100 && b >= 64 && b <= 127) return false;            // carrier-grade NAT
    if (a == 169 && b == 254) return false;                       // link-local
    if (a == 172 && b >= 16 && b <= 31) return false;             // private
    if (a == 192 && b == 0 && c == 0) return false;               // IETF protocol assignments
    if (a == 192 && b == 168) return false;                       // private
    if (a == 198 && (b == 18 || b == 19)) return false;           // benchmarking
    return true;
}

static bool IsPublicSocketAddress(const struct sockaddr *address) {
    if (address->sa_family == AF_INET) {
        return IsPublicIPv4(ntohl(reinterpret_cast<const struct sockaddr_in *>(address)->sin_addr.s_addr));
    }
    if (address->sa_family != AF_INET6) return false;
    const uint8_t *b = reinterpret_cast<const struct sockaddr_in6 *>(address)->sin6_addr.s6_addr;
    static const uint8_t kV4MappedPrefix[12] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff};
    static const uint8_t kNAT64Prefix[12] = {0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0};
    if (memcmp(b, kV4MappedPrefix, 12) == 0 || memcmp(b, kNAT64Prefix, 12) == 0) {
        return IsPublicIPv4((uint32_t)b[12] << 24 | (uint32_t)b[13] << 16 | (uint32_t)b[14] << 8 | b[15]);
    }
    // Only global unicast (2000::/3) is public; this excludes ::, ::1, fc00::/7, fe80::/10, ff00::/8.
    return (b[0] & 0xe0) == 0x20;
}

} // namespace

namespace vjdeck::cef {

/// Public http(s) media only: the proxy must never let a page read loopback, LAN or link-local
/// resources (IP cameras, routers) it could not read itself. Resolves the host, so it blocks:
/// never call it on the main (CEF UI) or CEF IO thread. A host whose DNS answer changes between
/// this check and the fetch (DNS rebinding) is not caught.
bool IsProxyableMediaURL(NSString *urlString) {
    NSURL *url = [NSURL URLWithString:urlString];
    NSString *scheme = url.scheme.lowercaseString;
    if (!url || !([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"])) return false;
    NSString *host = url.host.lowercaseString;
    if (host.length == 0) return false;
    if ([host isEqualToString:@"localhost"] || [host hasSuffix:@".localhost"] || [host hasSuffix:@".local"] ||
        [host hasSuffix:@".internal"] || [host hasSuffix:@".lan"] || [host hasSuffix:@".home.arpa"]) {
        return false;
    }
    if (![host containsString:@"."] && ![host containsString:@":"]) return false; // single-label intranet names

    struct addrinfo hints = {};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *results = nullptr;
    if (getaddrinfo(host.UTF8String, nullptr, &hints, &results) != 0 || !results) return false;
    bool allPublic = true;
    for (struct addrinfo *entry = results; entry; entry = entry->ai_next) {
        if (!entry->ai_addr || !IsPublicSocketAddress(entry->ai_addr)) {
            allPublic = false;
            break;
        }
    }
    freeaddrinfo(results);
    return allPublic;
}

} // namespace vjdeck::cef

namespace {

class VJDeckCORSMediaHandler : public CefResourceHandler, public CefURLRequestClient {
public:
    // Unread upstream bytes kept in memory. CefURLRequest has no backpressure, so past this the
    // upstream fetch is ended early; Chromium's media loader sees a short read and resumes with a
    // new Range request from where it stopped.
    static constexpr size_t kMaxBufferedBytes = 48 * 1024 * 1024;
    static constexpr int kMaxRedirects = 5;

    // CefResourceHandler (called in sequence on a CEF worker, not a fixed thread)
    bool Open(CefRefPtr<CefRequest> request, bool &handle_request, CefRefPtr<CefCallback> callback) override {
        CefRequest::HeaderMap original;
        request->GetHeaderMap(original);
        CefRequest::HeaderMap upstreamHeaders;
        for (const auto &entry : original) {
            if (HeaderNameEquals(entry.first, kProxiedRangeHeader)) {
                upstreamHeaders.insert(std::make_pair(CefString("Range"), entry.second));
            } else if (HeaderNameEquals(entry.first, "Range") || HeaderNameEquals(entry.first, "Origin") ||
                       HeaderNameEquals(entry.first, "Cookie")) {
                continue;
            } else {
                upstreamHeaders.insert(entry);
            }
        }

        CefRefPtr<CefRequest> upstream = CefRequest::Create();
        upstream->SetURL(request->GetURL());
        upstream->SetMethod("GET");
        upstream->SetHeaderMap(upstreamHeaders);
        upstream->SetReferrer(request->GetReferrerURL(), request->GetReferrerPolicy());
        // No UR_FLAG_ALLOW_STORED_CREDENTIALS: crossOrigin="anonymous" sends and saves no cookies.
        // Redirects are followed by hand (FollowRedirect) so every hop's host is checked first.
        upstream->SetFlags(UR_FLAG_STOP_ON_REDIRECT);

        {
            std::lock_guard<std::mutex> lock(mutex_);
            open_callback_ = callback;
        }
        CefRefPtr<VJDeckCORSMediaHandler> self(this);
        if (!PostToCEFIOThread([self, upstream]() { self->StartUpstreamOnIO(upstream); })) {
            std::lock_guard<std::mutex> lock(mutex_);
            open_callback_ = nullptr;
            handle_request = true; // cancel now
            return false;
        }
        handle_request = false;
        return true;
    }

    void GetResponseHeaders(CefRefPtr<CefResponse> response,
                            int64_t &response_length,
                            CefString &redirectUrl) override {
        std::lock_guard<std::mutex> lock(mutex_);
        response_length = -1;
        if (status_ <= 0) {
            response->SetError(ERR_FAILED);
            return;
        }
        response->SetStatus(status_);
        response->SetStatusText(status_text_);
        response->SetMimeType(mime_type_);
        if (!charset_.empty()) response->SetCharset(charset_);

        bool encoded = false;
        for (const auto &entry : headers_) {
            if (HeaderNameEquals(entry.first, "Content-Encoding")) {
                encoded = true;
                break;
            }
        }
        CefResponse::HeaderMap headers;
        int64_t contentLength = -1;
        for (const auto &entry : headers_) {
            // CefURLRequest already decoded any Content-Encoding, so neither it nor the encoded length
            // still describes the body handed on.
            if (HeaderNameEquals(entry.first, "Content-Encoding")) continue;
            if (HeaderNameEquals(entry.first, "Content-Length")) {
                if (encoded) continue;
                contentLength = strtoll(entry.second.ToString().c_str(), nullptr, 10);
            }
            if (HeaderNameEquals(entry.first, "Access-Control-Allow-Origin") ||
                HeaderNameEquals(entry.first, "Access-Control-Allow-Credentials") ||
                HeaderNameEquals(entry.first, "Set-Cookie")) {
                continue;
            }
            headers.insert(entry);
        }
        headers.insert(std::make_pair(CefString("Access-Control-Allow-Origin"), CefString("*")));
        response->SetHeaderMap(headers);
        if (contentLength > 0) response_length = contentLength;
    }

    bool Skip(int64_t bytes_to_skip, int64_t &bytes_skipped, CefRefPtr<CefResourceSkipCallback> callback) override {
        // Range is applied upstream (see kProxiedRangeHeader), so CEF has nothing to skip.
        bytes_skipped = bytes_to_skip == 0 ? 0 : -2;
        return bytes_to_skip == 0;
    }

    bool Read(void *data_out, int bytes_to_read, int &bytes_read, CefRefPtr<CefResourceReadCallback> callback) override {
        std::lock_guard<std::mutex> lock(mutex_);
        const size_t available = buffer_.size() - buffer_offset_;
        if (available > 0) {
            bytes_read = (int)CopyFromBufferLocked(data_out, (size_t)bytes_to_read);
            return true;
        }
        if (complete_) {
            bytes_read = failed_ ? ERR_FAILED : 0;
            return false;
        }
        pending_out_ = data_out;
        pending_length_ = bytes_to_read;
        pending_read_ = callback;
        bytes_read = 0;
        return true;
    }

    void Cancel() override {
        canceled_.store(true);
        {
            std::lock_guard<std::mutex> lock(mutex_);
            open_callback_ = nullptr;
            pending_read_ = nullptr;
            pending_out_ = nullptr;
        }
        CefRefPtr<VJDeckCORSMediaHandler> self(this);
        PostToCEFIOThread([self]() { self->ReleaseUpstream(true); });
    }

    // CefURLRequestClient (CEF IO thread, where the request was created)
    void OnRequestComplete(CefRefPtr<CefURLRequest> request) override {
        DeliverHeadersIfNeeded(request);
        std::string redirectTarget;
        CefRefPtr<CefResourceReadCallback> readCallback;
        int result = 0;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (redirect_pending_) {
                redirect_pending_ = false;
                redirectTarget.swap(redirect_target_);
            } else {
                complete_ = true;
                failed_ = request->GetRequestStatus() != UR_SUCCESS && !truncated_;
                if (pending_read_) {
                    readCallback = pending_read_;
                    pending_read_ = nullptr;
                    pending_out_ = nullptr;
                    result = failed_ ? ERR_FAILED : 0;
                }
            }
        }
        ReleaseUpstream(false);
        if (!redirectTarget.empty()) {
            FollowRedirect(redirectTarget);
            return;
        }
        if (readCallback) readCallback->Continue(result);
    }

    void OnUploadProgress(CefRefPtr<CefURLRequest>, int64_t, int64_t) override {}

    void OnDownloadProgress(CefRefPtr<CefURLRequest> request, int64_t, int64_t) override {
        DeliverHeadersIfNeeded(request);
    }

    void OnDownloadData(CefRefPtr<CefURLRequest> request, const void *data, size_t data_length) override {
        DeliverHeadersIfNeeded(request);
        if (canceled_.load() || data_length == 0) return;
        CefRefPtr<CefResourceReadCallback> readCallback;
        int delivered = 0;
        bool overBudget = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            // A redirect's own body, or a response whose head never reached the reader, is dropped.
            if (complete_ || redirect_pending_ || status_ <= 0) return;
            const char *bytes = static_cast<const char *>(data);
            size_t consumed = 0;
            if (pending_read_ && pending_out_) {
                consumed = std::min(data_length, (size_t)pending_length_);
                memcpy(pending_out_, bytes, consumed);
                delivered = (int)consumed;
                readCallback = pending_read_;
                pending_read_ = nullptr;
                pending_out_ = nullptr;
            }
            if (consumed < data_length) {
                buffer_.append(bytes + consumed, data_length - consumed);
            }
            if (buffer_.size() - buffer_offset_ > kMaxBufferedBytes) {
                // End the body here: the reader drains the buffer, then gets EOF.
                truncated_ = true;
                complete_ = true;
                overBudget = true;
            }
        }
        if (readCallback) readCallback->Continue(delivered);
        if (overBudget) ReleaseUpstream(true);
    }

    bool GetAuthCredentials(bool, const CefString &, int, const CefString &, const CefString &,
                            CefRefPtr<CefAuthCallback>) override {
        return false;
    }

private:
    /// CEF IO thread.
    void StartUpstreamOnIO(CefRefPtr<CefRequest> upstream) {
        if (canceled_.load()) return;
        current_upstream_ = upstream;
        url_request_ = CefURLRequest::Create(upstream, this, nullptr);
    }

    /// CEF IO thread. Checks the next hop off the IO thread (it resolves DNS), then fetches it with
    /// the same headers. The page only ever sees the final response, at the original URL.
    void FollowRedirect(const std::string &location) {
        if (canceled_.load()) return;
        CefRefPtr<CefRequest> previous = current_upstream_;
        if (!previous || ++redirect_count_ > kMaxRedirects) {
            FailBeforeHeaders();
            return;
        }
        NSString *base = [NSString stringWithUTF8String:previous->GetURL().ToString().c_str()];
        NSString *relative = [NSString stringWithUTF8String:location.c_str()];
        NSURL *baseURL = base ? [NSURL URLWithString:base] : nil;
        NSString *next = relative ? [NSURL URLWithString:relative relativeToURL:baseURL].absoluteString : nil;
        if (next.length == 0) {
            FailBeforeHeaders();
            return;
        }
        CefRequest::HeaderMap headers;
        previous->GetHeaderMap(headers);
        CefRefPtr<CefRequest> upstream = CefRequest::Create();
        upstream->SetURL([next UTF8String]);
        upstream->SetMethod("GET");
        upstream->SetHeaderMap(headers);
        upstream->SetReferrer(previous->GetReferrerURL(), previous->GetReferrerPolicy());
        upstream->SetFlags(UR_FLAG_STOP_ON_REDIRECT);

        CefRefPtr<VJDeckCORSMediaHandler> self(this);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            const bool allowed = IsProxyableMediaURL(next);
            PostToCEFIOThread([self, upstream, allowed]() {
                if (allowed) {
                    self->StartUpstreamOnIO(upstream);
                } else {
                    self->FailBeforeHeaders();
                }
            });
        });
    }

    void FailBeforeHeaders() {
        CefRefPtr<CefCallback> openCallback;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            headers_delivered_ = true;
            complete_ = true;
            failed_ = true;
            openCallback = open_callback_;
            open_callback_ = nullptr;
        }
        if (openCallback) openCallback->Cancel();
    }

    size_t CopyFromBufferLocked(void *out, size_t capacity) {
        const size_t available = buffer_.size() - buffer_offset_;
        const size_t count = std::min(available, capacity);
        memcpy(out, buffer_.data() + buffer_offset_, count);
        buffer_offset_ += count;
        if (buffer_offset_ == buffer_.size()) {
            buffer_.clear();
            buffer_offset_ = 0;
        } else if (buffer_offset_ > (1u << 20) && buffer_offset_ * 2 > buffer_.size()) {
            buffer_.erase(0, buffer_offset_);
            buffer_offset_ = 0;
        }
        return count;
    }

    /// The first progress/data/completion callback means the response head has arrived. A 3xx is
    /// held back instead and followed by OnRequestComplete.
    void DeliverHeadersIfNeeded(CefRefPtr<CefURLRequest> request) {
        CefRefPtr<CefCallback> openCallback;
        bool ok = false;
        {
            std::lock_guard<std::mutex> lock(mutex_);
            if (headers_delivered_ || redirect_pending_) return;
            CefRefPtr<CefResponse> response = request->GetResponse();
            const int status = response ? response->GetStatus() : 0;
            if (status >= 300 && status < 400 && status != 304) {
                std::string location = response->GetHeaderByName("Location").ToString();
                if (location.empty()) location = response->GetURL().ToString();
                if (!location.empty() && location != request->GetRequest()->GetURL().ToString()) {
                    redirect_pending_ = true;
                    redirect_target_ = location;
                    return;
                }
            }
            headers_delivered_ = true;
            if (status > 0) {
                status_ = status;
                status_text_ = response->GetStatusText().ToString();
                mime_type_ = response->GetMimeType().ToString();
                charset_ = response->GetCharset().ToString();
                response->GetHeaderMap(headers_);
                ok = true;
            }
            openCallback = open_callback_;
            open_callback_ = nullptr;
        }
        if (!openCallback) return;
        if (ok) {
            openCallback->Continue();
        } else {
            openCallback->Cancel();
        }
    }

    /// IO thread only. Drops the CefURLRequest (which holds a reference back to this client).
    void ReleaseUpstream(bool cancel) {
        CefRefPtr<CefURLRequest> request = url_request_;
        url_request_ = nullptr;
        if (cancel && request && request->GetRequestStatus() == UR_IO_PENDING) {
            request->Cancel();
        }
    }

    std::mutex mutex_;
    CefRefPtr<CefCallback> open_callback_;
    bool headers_delivered_ = false;
    bool redirect_pending_ = false;
    std::string redirect_target_;
    int status_ = 0;
    std::string status_text_;
    std::string mime_type_;
    std::string charset_;
    CefResponse::HeaderMap headers_;
    std::string buffer_;
    size_t buffer_offset_ = 0;
    bool complete_ = false;
    bool failed_ = false;
    bool truncated_ = false;
    void *pending_out_ = nullptr;
    int pending_length_ = 0;
    CefRefPtr<CefResourceReadCallback> pending_read_;
    std::atomic<bool> canceled_{false};
    // CEF IO thread only:
    CefRefPtr<CefURLRequest> url_request_;
    CefRefPtr<CefRequest> current_upstream_;
    int redirect_count_ = 0;

    IMPLEMENT_REFCOUNTING(VJDeckCORSMediaHandler);
};

class VJDeckCORSMediaRequestHandler : public CefResourceRequestHandler {
public:
    ReturnValue OnBeforeResourceLoad(CefRefPtr<CefBrowser> browser,
                                     CefRefPtr<CefFrame> frame,
                                     CefRefPtr<CefRequest> request,
                                     CefRefPtr<CefCallback> callback) override {
        CefRequest::HeaderMap headers;
        request->GetHeaderMap(headers);
        CefRequest::HeaderMap rewritten;
        bool moved = false;
        for (const auto &entry : headers) {
            if (HeaderNameEquals(entry.first, "Range")) {
                rewritten.insert(std::make_pair(CefString(kProxiedRangeHeader), entry.second));
                moved = true;
            } else {
                rewritten.insert(entry);
            }
        }
        if (moved) request->SetHeaderMap(rewritten);
        return RV_CONTINUE;
    }

    CefRefPtr<CefResourceHandler> GetResourceHandler(CefRefPtr<CefBrowser> browser,
                                                     CefRefPtr<CefFrame> frame,
                                                     CefRefPtr<CefRequest> request) override {
        return new VJDeckCORSMediaHandler();
    }

private:
    IMPLEMENT_REFCOUNTING(VJDeckCORSMediaRequestHandler);
};

} // namespace

CefRefPtr<CefResourceRequestHandler> vjdeck::cef::CreateCORSMediaRequestHandler() {
    return new VJDeckCORSMediaRequestHandler();
}
