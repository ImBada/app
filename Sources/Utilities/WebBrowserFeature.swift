/// The Web Browser runs on Apple silicon only: in an Intel build its window never opens, and its
/// buttons, menu items and Settings entries are hidden.
enum WebBrowserFeature {
    #if arch(arm64)
    static let isEnabled = true
    #else
    static let isEnabled = false
    #endif
}
