/// Effects, Master Layers and mini decks are held back for the ver2 milestone: their buttons and
/// menu items show in Debug builds only. The features themselves stay in every build.
enum Ver2Features {
    #if DEBUG
    static let isEnabled = true
    #else
    static let isEnabled = false
    #endif
}
