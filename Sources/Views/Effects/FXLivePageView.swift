import AppKit
import Combine

/// Shows a page as it is and passes on what is done on it. It fits in the view, whole, on a pattern
/// that shows where the page is clear.
final class FXLivePageView: NSView {
    let page: FXLivePage
    private(set) var typing = FXPageTyping()
    private let pattern = CALayer()
    private let picture = CALayer()
    /// The list of a pop-up menu.
    private let list = CALayer()
    private var listRect = CGRect.zero
    private var pointerCursor = NSCursor.arrow
    /// The pointer is over the page, or was when its button went down.
    private var isOver = false
    private var isDragging = false
    /// Where the letters being composed are, in the page.
    private var composedRect: CGRect?
    private var clickedAt = CGPoint.zero
    private var keyObservers: [NSObjectProtocol] = []
    private var stateObserver: AnyObject?
    /// What it has open for the page.
    private var question: NSAlert?
    private weak var commandMenu: NSMenu?
    /// A small page is shown larger, but not much: it would only be blurred.
    static let maxScale: CGFloat = 2

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(page: FXLivePage) {
        self.page = page
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = NSColor(white: 0.05, alpha: 1).cgColor
        pattern.backgroundColor = Self.squares
        for part in [pattern, picture, list] {
            part.contentsGravity = .resize
            // Nothing fades or slides when the page draws or the window changes.
            part.actions = Dictionary(uniqueKeysWithValues: ["contents", "bounds", "position", "hidden"].map { ($0, NSNull()) })
            layer?.addSublayer(part)
        }
        list.isHidden = true
        stateObserver = page.$state.map { SIMD2($0.width, $0.height) }.removeDuplicates().dropFirst().sink { [weak self] _ in
            // Published before it is set.
            DispatchQueue.main.async { self?.needsLayout = true }
        }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                                       owner: self))
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Grey squares, as image editors show what is clear.
    private static let squares: CGColor = {
        let side: CGFloat = 8
        let image = NSImage(size: NSSize(width: side * 2, height: side * 2), flipped: false) { rect in
            NSColor(white: 0.15, alpha: 1).setFill()
            rect.fill()
            NSColor(white: 0.2, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: side, height: side).fill()
            NSRect(x: side, y: side, width: side, height: side).fill()
            return true
        }
        return NSColor(patternImage: image).cgColor
    }()

    // MARK: Place

    private var pageSize: CGSize { CGSize(width: max(page.state.width, 1), height: max(page.state.height, 1)) }

    /// How many points a CSS pixel covers.
    var scale: CGFloat {
        min(bounds.width / pageSize.width, bounds.height / pageSize.height, Self.maxScale)
    }

    /// The page in the view.
    var pageRect: CGRect {
        let size = CGSize(width: pageSize.width * scale, height: pageSize.height * scale)
        return backingAlignedRect(CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                                         width: size.width, height: size.height), options: .alignAllEdgesNearest)
    }

    func pagePoint(_ event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil), rect = pageRect
        return CGPoint(x: (point.x - rect.minX) / scale, y: (point.y - rect.minY) / scale)
    }

    private func viewRect(_ rect: CGRect) -> CGRect {
        CGRect(x: pageRect.minX + rect.minX * scale, y: pageRect.minY + rect.minY * scale,
               width: rect.width * scale, height: rect.height * scale)
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pattern.frame = pageRect
        picture.frame = pageRect
        list.frame = viewRect(listRect)
        CATransaction.commit()
        useIfShown()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        useIfShown()
    }

    // MARK: Showing

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        keyObservers.forEach(NotificationCenter.default.removeObserver)
        keyObservers = []
        if newWindow == nil { stop() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        page.onEvent = { [weak self] in self?.handle($0) }
        show(page.picture)
        keyObservers = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.didChangeOcclusionStateNotification].map {
            NotificationCenter.default.addObserver(forName: $0, object: window, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateFocus()
                    self?.useIfShown()
                }
            }
        }
        needsLayout = true
        // Opened to be used. Not in the middle of the window's own update.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, !(window.firstResponder is NSTextView) else { return }
            window.makeFirstResponder(self)
        }
    }

    /// The page draws for the tab while somebody can see it.
    private func useIfShown() {
        guard let window, window.occlusionState.contains(.visible), scale > 0 else { return page.use(density: 0) }
        page.use(density: Float(scale * window.backingScaleFactor))
    }

    private func stop() {
        endComposing()
        leave()
        takeBackQuestion()
        page.onEvent = nil
        page.stopUsing()
        show(nil)
    }

    private func show(_ surface: IOSurfaceRef?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.contents = surface
        CATransaction.commit()
    }

    private func handle(_ event: FXPageEvent) {
        switch event {
        case .drew(let surface): show(surface)
        case .failed: show(nil)
        case .cursor(let cursor):
            pointerCursor = cursor
            if isOver { cursor.set() }
        case .toolTip(let text): toolTip = text.isEmpty ? nil : text
        case .composing(let rect):
            composedRect = rect
            inputContext?.invalidateCharacterCoordinates()
        case .list(let surface, let rect):
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            listRect = rect
            list.frame = viewRect(rect)
            list.contents = surface
            list.isHidden = surface == nil
            CATransaction.commit()
        case .commands(let commands, let choose): offer(commands, choose: choose)
        case .asks(let question): ask(question)
        case .takesBackQuestion: takeBackQuestion()
        case .started, .moved, .titled, .loading, .wantsToOpen, .editing: break
        }
    }

    private func offer(_ commands: [FXPageCommand?], choose: @escaping (FXPageCommand?) -> Void) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        var picked: FXPageCommand?
        for command in commands {
            guard let command else {
                menu.addItem(.separator())
                continue
            }
            let item = DeckClosureMenuItem(title: command.title) { picked = command }
            item.isEnabled = command.isEnabled
            menu.addItem(item)
        }
        commandMenu = menu
        // Not inside of what Chromium is just doing. Nor from the main queue, which would then wait for the
        // menu to close, and with it MIDI, OSC and the pages' drawing.
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.window != nil else { return choose(nil) }
                // The menu takes the button's release.
                self.isDragging = false
                menu.popUp(positioning: nil, at: self.clickedAt, in: self)
                // The item does its work after the menu has gone.
                DispatchQueue.main.async { choose(picked) }
            }
        }
    }

    /// The page has gone, or its tab: nobody waits for the answer.
    private func takeBackQuestion() {
        commandMenu?.cancelTracking()
        guard let sheet = question?.window, let parent = sheet.sheetParent else { return }
        parent.endSheet(sheet, returnCode: .abort)
    }

    private func ask(_ question: FXPageQuestion) {
        guard let window else { return question.answer(false, "") }
        let alert = NSAlert()
        alert.messageText = page.state.title.isEmpty ? "The page asks" : page.state.title
        alert.informativeText = question.question
        alert.addButton(withTitle: "OK")
        if question.canCancel { alert.addButton(withTitle: "Cancel") }
        var field: NSTextField?
        if let text = question.text {
            let entry = NSTextField(string: text)
            entry.frame.size = NSSize(width: 230, height: 22)
            alert.accessoryView = entry
            alert.window.initialFirstResponder = entry
            field = entry
        }
        self.question = alert
        alert.beginSheetModal(for: window) { [weak self] response in
            self?.question = nil
            question.answer(response == .alertFirstButtonReturn, field?.stringValue ?? "")
        }
    }

    // MARK: Keyboard focus

    private func updateFocus() {
        let hasKeyboard = window?.isKeyWindow == true && window?.firstResponder === self
        // The page keeps the syllable when it loses the keyboard. Kept here too, it would be typed again.
        if !hasKeyboard { endComposing() }
        page.setFocused(hasKeyboard)
    }

    override func becomeFirstResponder() -> Bool {
        page.setFocused(window?.isKeyWindow == true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        endComposing()
        page.setFocused(false)
        return true
    }

    /// The syllable stays as it is on the page, and the input method lets go of it.
    private func endComposing() {
        guard typing.isComposing else { return }
        typing.finish().forEach(page.send)
        inputContext?.discardMarkedText()
    }

    // MARK: Mouse

    override func cursorUpdate(with event: NSEvent) {
        (pageRect.contains(convert(event.locationInWindow, from: nil)) ? pointerCursor : .arrow).set()
    }

    private func move(_ event: NSEvent) {
        if isDragging || pageRect.contains(convert(event.locationInWindow, from: nil)) {
            isOver = true
            page.send(.mouse(event, at: pagePoint(event)))
        } else {
            leave()
        }
    }

    /// The pointer leaves the page, which may have been under it.
    private func leave() {
        guard isOver else { return }
        isOver = false
        isDragging = false
        NSCursor.arrow.set()
        guard let event = NSEvent.enterExitEvent(with: .mouseExited, location: .zero, modifierFlags: [], timestamp: 0,
                                                 windowNumber: window?.windowNumber ?? 0, context: nil, eventNumber: 0,
                                                 trackingNumber: 0, userData: nil) else { return }
        page.send(.mouse(event, at: CGPoint(x: -1, y: -1)))
    }

    private func press(_ event: NSEvent) {
        endComposing()
        window?.makeFirstResponder(self)
        clickedAt = convert(event.locationInWindow, from: nil)
        guard pageRect.contains(clickedAt) else { return }
        isOver = true
        isDragging = true
        page.send(.mouse(event, at: pagePoint(event)))
    }

    private func release(_ event: NSEvent) {
        guard isDragging else { return }
        page.send(.mouse(event, at: pagePoint(event)))
        isDragging = false
        if !pageRect.contains(convert(event.locationInWindow, from: nil)) { leave() }
    }

    override func mouseMoved(with event: NSEvent) { move(event) }
    override func mouseEntered(with event: NSEvent) { move(event) }
    override func mouseExited(with event: NSEvent) { if !isDragging { leave() } }
    override func mouseDown(with event: NSEvent) { press(event) }
    override func mouseDragged(with event: NSEvent) { if isDragging { move(event) } }
    override func mouseUp(with event: NSEvent) { release(event) }
    override func rightMouseDown(with event: NSEvent) { press(event) }
    override func rightMouseDragged(with event: NSEvent) { if isDragging { move(event) } }
    override func rightMouseUp(with event: NSEvent) { release(event) }
    override func otherMouseDown(with event: NSEvent) { press(event) }
    override func otherMouseDragged(with event: NSEvent) { if isDragging { move(event) } }
    override func otherMouseUp(with event: NSEvent) { release(event) }

    override func scrollWheel(with event: NSEvent) {
        if pageRect.contains(convert(event.locationInWindow, from: nil)) { page.send(.scroll(event, at: pagePoint(event))) }
    }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        NSCursor.setHiddenUntilMouseMoves(page.isTyping)
        typing.beginKey()
        // Where there is no text to type in, an input method must not make syllables of the page's keys.
        if page.isTyping || typing.isComposing { inputContext?.handleEvent(event) }
        typing.endKey(event).forEach(page.send)
    }

    override func keyUp(with event: NSEvent) { page.send(.key(event, .up)) }

    override func flagsChanged(with event: NSEvent) {
        let flag: NSEvent.ModifierFlags
        switch event.keyCode {
        case 54, 55: flag = .command
        case 56, 60: flag = .shift
        case 57: flag = .capsLock
        case 58, 61: flag = .option
        case 59, 62: flag = .control
        default: return
        }
        page.send(.key(event, event.modifierFlags.contains(flag) ? .down : .up))
    }

    /// The menu's keys come here without the input method hearing of them.
    private func edit(_ edit: FXPageInput.Edit) {
        endComposing()
        page.send(.edit(edit))
    }

    @objc func undo(_ sender: Any?) { edit(.undo) }
    @objc func redo(_ sender: Any?) { edit(.redo) }
    @objc func cut(_ sender: Any?) { edit(.cut) }
    @objc func copy(_ sender: Any?) { edit(.copy) }
    @objc func paste(_ sender: Any?) { edit(.paste) }
    @objc func delete(_ sender: Any?) { edit(.delete) }
    override func selectAll(_ sender: Any?) { edit(.selectAll) }
}

extension FXLivePageView: @preconcurrency NSTextInputClient {
    private static func text(_ string: Any) -> String { (string as? NSAttributedString)?.string ?? string as? String ?? "" }

    func insertText(_ string: Any, replacementRange: NSRange) { typing.insert(Self.text(string)).forEach(page.send) }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        typing.compose(Self.text(string), selection: selectedRange).forEach(page.send)
    }

    func unmarkText() { typing.finish().forEach(page.send) }
    override func doCommand(by selector: Selector) { typing.perform(selector) }

    func hasMarkedText() -> Bool { typing.isComposing }
    func markedRange() -> NSRange { typing.markedRange }
    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    /// Where the input method's own window goes: at the letters, or where the text was clicked.
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let rect = composedRect.map(viewRect) ?? CGRect(origin: clickedAt, size: CGSize(width: 1, height: 16))
        return window?.convertToScreen(convert(rect, to: nil)) ?? .zero
    }
}
