import AppKit

/// AppKit entry point. `AppDelegate` builds the main menu and every deck window.
@main
enum VJDeckApp {
    @MainActor private static let delegate = AppDelegate()

    @MainActor static func main() {
        NSApplication.shared.delegate = delegate
        _ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
    }
}
