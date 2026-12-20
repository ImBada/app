// The Web Browser is Apple silicon only (WebBrowserFeature): an Intel build leaves CEF out.
#if defined(__arm64__)

#import <Foundation/Foundation.h>
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wcomma"
#include "include/cef_app.h"
#include "include/cef_sandbox_mac.h"
#include "include/wrapper/cef_library_loader.h"
#pragma clang diagnostic pop

int main(int argc, char* argv[]) {
    // Enter the Chromium sandbox before loading the framework, as CEF requires. This loads
    // libcef_sandbox.dylib from the framework next to the helper bundles and applies the Seatbelt
    // profile the browser process sends for this process type. When the browser asks for no
    // sandbox (`--no-sandbox`, or a process type Chromium runs unsandboxed) it applies nothing and
    // succeeds; when a requested sandbox cannot be entered, the helper exits instead of running
    // web content unsandboxed. The helper's stderr goes nowhere, so failures are logged with NSLog.
    CefScopedSandboxContext sandbox_context;
    if (!sandbox_context.Initialize(argc, argv)) {
        NSLog(@"[VJDeckCEF] Helper could not enter the Chromium sandbox; exiting");
        return 1;
    }

    CefScopedLibraryLoader library_loader;
    if (!library_loader.LoadInHelper()) {
        NSLog(@"[VJDeckCEF] Helper failed to load Chromium Embedded Framework.framework");
        return 1;
    }
    CefMainArgs main_args(argc, argv);
    return CefExecuteProcess(main_args, nullptr, nullptr);
}

#else

// Intel build: the helper is not embedded (no CEF), but the target still builds.
int main(void) { return 1; }

#endif
