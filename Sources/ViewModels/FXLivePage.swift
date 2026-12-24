import AppKit
import Combine
import IOSurface

/// A page that is open for effects, for somebody to use: a tab of the Web Browser shows it as it is and
/// passes on clicks and typing. The page is the effects', so it goes on when the tab closes.
@MainActor
final class FXLivePage: Identifiable {
    struct State: Equatable {
        /// Where the page is now, which may be another address than the effect's.
        var address = ""
        var title = ""
        var isLoading = false
        var canGoBack = false
        var canGoForward = false
        /// Why nothing shows.
        var failure: String?
        /// In CSS pixels.
        var width = 0
        var height = 0
        /// Whose effects show it.
        var scopes: [FXScope] = []
        /// One of those effects is on.
        var isOn = false
        /// No effect shows it any more, and it is gone.
        var isClosed = false
    }

    nonisolated let id = UUID()
    @Published private(set) var state = State()
    /// The page's last picture, nil where it has drawn none that counts.
    private(set) var picture: IOSurfaceRef?
    /// What the page says to whoever uses it.
    var onEvent: ((FXPageEvent) -> Void)?
    /// It opens another window, as for signing in.
    var openAddress: (String) -> Void = { _ in }
    /// Typing goes to a text on the page. It then keeps keys from the ones that are mapped.
    var isTyping: Bool { isFocused && isEditingText }

    /// How many device pixels a CSS pixel covers where the page is used, 0 while it is not.
    private(set) var density: Float = 0
    var isUsed: Bool { density > 0 }
    private var isFocused = false
    private var isEditingText = false
    private weak var browser: FXPageBrowser?
    private let reloadPage: () -> Void
    private let wake: () -> Void

    /// `wake` is called when the page has to draw for its user.
    init(reload: @escaping () -> Void = {}, wake: @escaping () -> Void = {}) {
        reloadPage = reload
        self.wake = wake
    }

    // MARK: From the page

    func update(_ change: (inout State) -> Void) {
        var next = state
        change(&next)
        if next != state { state = next }
    }

    func attach(_ browser: FXPageBrowser?) {
        self.browser = browser
        if isFocused { browser?.setFocused(true) }
    }

    /// No effect shows it any more, and its browser is gone.
    func end() {
        takeBackQuestion()
        attach(nil)
        update { $0.isClosed = true }
    }

    /// The page stands still until its question is answered, and no other could take its place.
    func takeBackQuestion() { onEvent?(.takesBackQuestion) }

    func forgetPicture() { picture = nil }

    func handle(_ event: FXPageEvent) {
        switch event {
        case .drew(let surface): picture = surface
        case .moved(let address): update { $0.address = address }
        case .titled(let title): update { $0.title = title }
        case .loading(let isLoading, let canGoBack, let canGoForward):
            update { ($0.isLoading, $0.canGoBack, $0.canGoForward) = (isLoading, canGoBack, canGoForward) }
        case .started: isEditingText = false
        case .editing(let isEditing): isEditingText = isEditing
        case .wantsToOpen(let address): openAddress(address)
        case .failed: isEditingText = false
        case .cursor, .toolTip, .composing, .list, .commands, .asks, .takesBackQuestion: break
        }
        if let onEvent { return onEvent(event) }
        // Nobody can see it. The page must have an answer all the same.
        switch event {
        case .commands(_, let choose): choose(nil)
        case .asks(let question): question.answer(false, "")
        default: break
        }
    }

    // MARK: From whoever uses it

    /// Has the page draw, also while no output shows it.
    func use(density: Float) {
        guard density != self.density else { return }
        let wasUsed = isUsed
        self.density = density
        if !wasUsed { wake() }
    }

    func stopUsing() {
        density = 0
        setFocused(false)
    }

    func setFocused(_ isFocused: Bool) {
        guard isFocused != self.isFocused else { return }
        self.isFocused = isFocused
        browser?.setFocused(isFocused)
    }

    func send(_ input: FXPageInput) { browser?.send(input) }

    /// Back to the effect's address.
    func reload() { reloadPage() }
    func goBack() { browser?.goBack() }
    func goForward() { browser?.goForward() }
    func stopLoading() { browser?.stopLoading() }
}
