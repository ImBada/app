// Internal to the CEF bridge: state, helpers and entry points shared between the
// VJDeckCEF*.mm translation units. Not part of the Swift bridging header.

#pragma once

#import "VJDeckCEFBridge.h"
#import <Cocoa/Cocoa.h>

#include <algorithm>
#include <atomic>
#include <cfloat>
#include <functional>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <unordered_map>
#include <vector>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wcomma"
#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_browser.h"
#include "include/cef_browser_process_handler.h"
#include "include/cef_client.h"
#include "include/cef_cookie.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_display_handler.h"
#include "include/cef_keyboard_handler.h"
#include "include/cef_life_span_handler.h"
#include "include/cef_load_handler.h"
#include "include/cef_render_handler.h"
#include "include/cef_request_handler.h"
#include "include/cef_resource_handler.h"
#include "include/cef_resource_request_handler.h"
#include "include/cef_response_filter.h"
#include "include/cef_task.h"
#include "include/cef_urlrequest.h"
#include "include/wrapper/cef_library_loader.h"
#pragma clang diagnostic pop

namespace vjdeck::cef {

// MARK: - Shared runtime state

inline std::atomic<bool> g_cefShuttingDown{false};
inline std::atomic<int> g_liveBrowserCount{0};

/// Runs `block` once CEF's request context is ready (main thread only). VJDeckCEFRuntime.mm.
void PerformWhenContextReady(dispatch_block_t block);
/// Brings the message pump's heartbeat back to 30 Hz (it slows to 2 Hz while Chromium has no browser). Call it
/// when a browser is created or other browser-less work starts. VJDeckCEFRuntime.mm.
void WakeMessagePumpHeartbeat();

// MARK: - CEF IO thread tasks

class VJDeckClosureTask : public CefTask {
public:
    explicit VJDeckClosureTask(std::function<void()> fn) : fn_(std::move(fn)) {}
    void Execute() override {
        if (fn_) fn_();
    }

private:
    std::function<void()> fn_;
    IMPLEMENT_REFCOUNTING(VJDeckClosureTask);
};

/// False when CEF refused the task (e.g. while shutting down); the closure then never runs.
inline bool PostToCEFIOThread(std::function<void()> fn) {
    return CefPostTask(TID_IO, new VJDeckClosureTask(std::move(fn)));
}

// MARK: - URL & header helpers

inline std::string StripURLFragment(const std::string &url) {
    const size_t hash = url.find('#');
    return hash == std::string::npos ? url : url.substr(0, hash);
}

inline bool HeaderNameEquals(const CefString &name, const char *expected) {
    return strcasecmp(name.ToString().c_str(), expected) == 0;
}

// MARK: - CORS Media Proxy (VJDeckCEFCORSMediaProxy.mm)

/// Public http(s) media only. Resolves the host, so it blocks: never call it on the main (CEF UI)
/// or CEF IO thread.
bool IsProxyableMediaURL(NSString *urlString);
/// Proxies an allowlisted RT_MEDIA request and answers it with CORS headers.
CefRefPtr<CefResourceRequestHandler> CreateCORSMediaRequestHandler();

// MARK: - Passive Media Manifest Observer (VJDeckCEFManifestObserver.mm)

/// Captures HLS/DASH manifest responses for the current navigation (`capturedGen`) and reports
/// them to the tab delegate.
CefRefPtr<CefResourceRequestHandler> CreateMediaObserverRequestHandler(
    NSUUID *tabID,
    __weak id<VJDeckCEFTabDelegate> delegate,
    std::shared_ptr<std::atomic<uint64_t>> navGeneration,
    uint64_t capturedGen);

// MARK: - Tab Clients (VJDeckCEFTabController.mm)

/// Closes every live tab browser and its OSR mirrors (before CefShutdown).
void CloseAllTabClients();
/// Drops the registry of live tab clients once shutdown has pumped their closes.
void ForgetTabClients();

// MARK: - Browsing Data (VJDeckCEFBrowsingData.mm)

NSURL *VJDeckProfileDirectoryURL();
NSURL *VJDeckDiskCacheDirectoryURL();
BOOL VJDeckDeleteCookieFilesOnDisk();
BOOL VJDeckDeleteDiskCacheOnDisk();
void VJDeckDeleteAllCookies(std::function<void(bool)> done);
/// Runs one DevTools method in a hidden windowless browser. Main thread only, after the request
/// context is ready.
void RunDevToolsMethod(const std::string &method, std::function<void(bool)> completion);
/// Completes every pending DevTools method runner with failure and closes its browser.
void FinishAllDevToolsRunners();
bool HasDevToolsRunners();
void ForgetDevToolsRunners();

} // namespace vjdeck::cef
