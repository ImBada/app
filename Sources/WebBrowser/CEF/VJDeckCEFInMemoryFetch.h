#pragma once

#import "VJDeckCEFInternal.h"

// The class is moved verbatim from an implementation file, where partial nullability
// annotations do not warn.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"

namespace vjdeck::cef {

// MARK: - Zero-Disk-Cache In-Memory URL Fetch (origin-scoped read-only cookie snapshot)

class VJDeckInMemoryFetchClient : public CefURLRequestClient {
public:
    static constexpr int kMaxRedirects = 5;

    using CompletionBlock = void (^)(NSData * _Nullable data,
                                     NSInteger statusCode,
                                     NSString * _Nullable mimeType,
                                     NSString * _Nullable finalURL,
                                     NSString * _Nullable contentRange,
                                     int64_t expectedTotalBytes);

    VJDeckInMemoryFetchClient(NSString *initialURL,
                              NSString * _Nullable pageOriginURL,
                              NSDictionary<NSString *, NSString *> * _Nullable headers,
                              size_t maxBytes,
                              NSTimeInterval timeoutSeconds,
                              CompletionBlock completion,
                              std::function<void()> onDone)
        : current_url_([initialURL copy]),
          page_origin_url_([pageOriginURL copy]),
          current_headers_(SanitizeInitialHeaders(headers)),
          max_bytes_(maxBytes),
          timeout_seconds_(timeoutSeconds),
          completion_([completion copy]),
          on_done_(std::move(onDone)),
          buffer_([NSMutableData data]) {}

    void StartOnIO(CefRefPtr<CefRequestContext> context);

    void Cancel();

    void OnRequestComplete(CefRefPtr<CefURLRequest> request) override;

    void OnUploadProgress(CefRefPtr<CefURLRequest> request, int64_t current, int64_t total) override {}

    void OnDownloadProgress(CefRefPtr<CefURLRequest> request, int64_t current, int64_t total) override;

    void OnDownloadData(CefRefPtr<CefURLRequest> request, const void *data, size_t data_length) override;

    bool GetAuthCredentials(bool isProxy,
                            const CefString &host,
                            int port,
                            const CefString &realm,
                            const CefString &scheme,
                            CefRefPtr<CefAuthCallback> callback) override;

private:
    static NSDictionary<NSString *, NSString *> *SanitizeInitialHeaders(
        NSDictionary<NSString *, NSString *> * _Nullable headers);

    static NSDictionary<NSString *, NSString *> *StripCredentialHeaders(
        NSDictionary<NSString *, NSString *> * _Nullable headers);

    void OnTimeoutOnIO();

    void BeginHopOnIO();

    void LaunchRequestOnIO(const std::string &cookieHeader);

    bool FollowRedirectOnIO(const std::string &locationStr);

    void Finish(NSData *data,
                NSInteger statusCode,
                NSString *mimeType,
                NSString *finalURL,
                NSString *contentRange,
                int64_t expectedTotal);

    NSString *current_url_;
    NSString *page_origin_url_;
    NSDictionary<NSString *, NSString *> *current_headers_;
    size_t max_bytes_;
    NSTimeInterval timeout_seconds_;
    bool timeout_scheduled_ = false;
    int redirect_count_ = 0;
    std::mutex finish_mutex_;
    bool finished_ = false;
    std::atomic<bool> finished_flag_{false};
    CompletionBlock completion_;
    std::function<void()> on_done_;
    NSMutableData *buffer_;
    std::atomic<bool> cancelled_{false};
    std::atomic<bool> overflowed_{false};
    std::atomic<int64_t> expected_total_{-1};
    CefRefPtr<CefRequestContext> request_context_;
    CefRefPtr<CefURLRequest> url_request_;

    IMPLEMENT_REFCOUNTING(VJDeckInMemoryFetchClient);
};

} // namespace vjdeck::cef

#pragma clang diagnostic pop
