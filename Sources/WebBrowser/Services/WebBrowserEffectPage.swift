import AppKit

/// The hidden Chromium browser of a web page that effects show (`FXPageModel`).
@MainActor
final class WebBrowserEffectPage: NSObject, FXPageBrowser {
    private let source: VJDeckCEFSource
    private let handle: @MainActor (FXPageEvent) -> Void

    /// Nil when Chromium cannot start.
    init?(_ page: FXWebPage, density: Float, isMuted: Bool, handle: @escaping @MainActor (FXPageEvent) -> Void) {
        guard let source = VJDeckCEFSource(urlString: page.address, script: page.script, width: page.width, height: page.height,
                                           density: density, muted: isMuted) else { return nil }
        self.source = source
        self.handle = handle
        super.init()
        source.delegate = self
    }

    func load(_ address: String) { source.loadURLString(address) }
    func reload() { source.reload() }
    func goBack() { source.goBack() }
    func goForward() { source.goForward() }
    func stopLoading() { source.stopLoading() }
    func resize(width: Int, height: Int) { source.resize(toWidth: width, height: height) }
    func setDensity(_ density: Float) { source.setDensity(density) }
    func setScript(_ script: String) { source.setScript(script) }
    func setMuted(_ isMuted: Bool) { source.setAudioMuted(isMuted) }
    func setHidden(_ isHidden: Bool) { source.setHidden(isHidden) }
    func draw() { source.draw() }
    func close() { source.close() }
    func setFocused(_ isFocused: Bool) { source.setFocused(isFocused) }

    func send(_ input: FXPageInput) {
        switch input {
        case .mouse(let event, let point): source.sendMouse(event, at: point)
        case .scroll(let event, let point): source.sendScroll(event, at: point)
        case .key(let event, let phase):
            let native: VJDeckCEFSource.KeyPhase = switch phase {
            case .down: .down
            case .character: .character
            case .up: .up
            }
            source.sendKey(event, phase: native)
        case .insert(let text): source.insertText(text)
        case .compose(let text, let selection): source.composeText(text, selection: selection)
        case .finishComposing: source.finishComposing()
        case .cancelComposing: source.cancelComposing()
        case .edit(let edit):
            let native: VJDeckCEFSource.Edit = switch edit {
            case .undo: .undo
            case .redo: .redo
            case .cut: .cut
            case .copy: .copy
            case .paste: .paste
            case .delete: .delete
            case .selectAll: .selectAll
            }
            source.edit(native)
        case .run(let script): source.runScript(script)
        }
    }
}

extension WebBrowserEffectPage: @preconcurrency VJDeckCEFSourceDelegate {
    func sourceDidDraw(_ surface: IOSurfaceRef) { handle(.drew(surface)) }
    func sourceDidStart() { handle(.started) }
    func sourceDidFail(_ reason: String) { handle(.failed(reason)) }
    func sourceDidMove(toURLString address: String) { handle(.moved(address)) }
    func sourceDidChangeTitle(_ title: String) { handle(.titled(title)) }
    func sourceIsLoading(_ isLoading: Bool, canGoBack: Bool, canGoForward: Bool) {
        handle(.loading(isLoading, canGoBack: canGoBack, canGoForward: canGoForward))
    }
    func sourceWants(toOpenURLString address: String) { handle(.wantsToOpen(address)) }
    func sourceDidChange(_ cursor: NSCursor) { handle(.cursor(cursor)) }
    func sourceDidChangeToolTip(_ toolTip: String) { handle(.toolTip(toolTip)) }
    func sourceIsEditingText(_ isEditing: Bool) { handle(.editing(isEditing)) }
    func sourceDidPlaceComposition(_ rect: NSRect) { handle(.composing(at: rect)) }
    func sourceDidDrawList(_ surface: IOSurfaceRef?, at rect: NSRect) { handle(.list(surface, at: rect)) }
    func sourceOffersCommands(_ commands: [[String: Any]], choose: @escaping (Int) -> Void) {
        let items = commands.map { command -> FXPageCommand? in
            guard let number = command["command"] as? Int, let title = command["title"] as? String else { return nil }
            return FXPageCommand(number: number, title: title, isEnabled: command["enabled"] as? Bool ?? true)
        }
        handle(.commands(items, choose: { choose($0?.number ?? -1) }))
    }
    func sourceAsks(_ question: String, text: String?, canCancel: Bool, answer: @escaping (Bool, String) -> Void) {
        handle(.asks(FXPageQuestion(question: question, text: text, canCancel: canCancel, answer: answer)))
    }
    func sourceTakesBackItsQuestion() { handle(.takesBackQuestion) }
}
