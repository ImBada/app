/// Effects, Master Layers and mini decks are held back for the ver2 milestone: their buttons and
/// menu items show in Debug builds only. The features themselves stay in every build.
enum Ver2Features {
    #if DEBUG
    static let isEnabled = true
    #else
    static let isEnabled = false
    #endif
}

/// The Web Browser runs on Apple silicon only: in an Intel build its window never opens, and its
/// buttons, menu items and Settings entries are hidden, as for the ver2 features.
enum WebBrowserFeature {
    #if arch(arm64)
    static let isEnabled = true
    #else
    static let isEnabled = false
    #endif
}
