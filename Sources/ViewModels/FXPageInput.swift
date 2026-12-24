import AppKit

/// What somebody does on a page (`FXLivePage`). Points are in the page's CSS pixels, from its top left.
enum FXPageInput {
    /// Any mouse event. One that says that the pointer has left ends what it was over.
    case mouse(NSEvent, at: CGPoint)
    case scroll(NSEvent, at: CGPoint)
    case key(NSEvent, KeyPhase)
    /// Types a text, in place of the one being composed if there is one.
    case insert(String)
    /// The letters that an input method is composing, and what is selected in them.
    case compose(String, selection: NSRange)
    /// Keeps the letters being composed as they are.
    case finishComposing
    case cancelComposing
    case edit(Edit)
    /// Runs a script in the frame that has the keyboard.
    case run(String)

    enum KeyPhase {
        case down
        /// The letter that the key types.
        case character
        case up
    }

    enum Edit { case undo, redo, cut, copy, paste, delete, selectAll }
}

/// A command for a right click on a page.
struct FXPageCommand: Equatable {
    let number: Int
    let title: String
    let isEnabled: Bool
}

/// A dialog of the page, which stands still until `answer` has been called, once.
struct FXPageQuestion {
    let question: String
    /// What it suggests where it asks for a text.
    let text: String?
    let canCancel: Bool
    let answer: (_ isOK: Bool, _ text: String) -> Void
}

/// Turns what AppKit's text input says about a key into what the page is told. An input method, as for
/// Korean, says several things for one key: that the syllable before is finished, that another has begun,
/// and that the key did something else besides. They reach the page in that order.
struct FXPageTyping {
    /// The letters being composed, empty for none.
    private(set) var composed = ""
    private var selection = NSRange(location: 0, length: 0)
    private var isInKey = false

    // Of the key being handled.
    private var wasComposing = false
    private var inserted = ""
    private var hasComposedAnew = false
    private var isFinished = false
    private var command: Selector?

    var isComposing: Bool { !composed.isEmpty }
    var markedRange: NSRange { isComposing ? NSRange(location: 0, length: (composed as NSString).length) : NSRange(location: NSNotFound, length: 0) }

    mutating func beginKey() {
        isInKey = true
        wasComposing = isComposing
        inserted = ""
        hasComposedAnew = false
        isFinished = false
        command = nil
    }

    // What the input method says. Outside of a key, as from the emoji panel, it counts at once.

    mutating func insert(_ text: String) -> [FXPageInput] {
        composed = ""
        guard isInKey else { return [.insert(text)] }
        inserted += text
        return []
    }

    mutating func compose(_ text: String, selection: NSRange) -> [FXPageInput] {
        let wasComposing = isComposing
        composed = text
        self.selection = selection
        guard isInKey else { return text.isEmpty ? (wasComposing ? [.cancelComposing] : []) : [.compose(text, selection: selection)] }
        hasComposedAnew = true
        return []
    }

    mutating func finish() -> [FXPageInput] {
        guard isComposing else { return [] }
        composed = ""
        guard isInKey else { return [.finishComposing] }
        isFinished = true
        return []
    }

    mutating func perform(_ command: Selector) {
        self.command = command
    }

    /// What the page is told about the key.
    mutating func endKey(_ event: NSEvent) -> [FXPageInput] {
        isInKey = false
        var inputs: [FXPageInput] = []
        if !wasComposing, !isComposing, (inserted as NSString).length <= 1 {
            // An input method may have typed another letter than the key's, such as a full-width space.
            if !inserted.isEmpty, inserted != event.characters { return [.key(event, .down), .insert(inserted)] }
            return Self.pressed(event) + Self.moved(by: command)
        }
        if !inserted.isEmpty {
            inputs.append(.insert(inserted))
        } else if wasComposing, !isComposing {
            inputs.append(isFinished ? .finishComposing : .cancelComposing)
        }
        if isComposing {
            if hasComposedAnew { inputs.append(.compose(composed, selection: selection)) }
        } else if let command {
            // The key ended the syllable and does its own work too, such as Return or an arrow.
            inputs += Self.pressed(event) + Self.moved(by: command)
        }
        return inputs
    }

    /// A key as a page hears it: that it went down, and the letter that it types.
    private static func pressed(_ event: NSEvent) -> [FXPageInput] {
        guard types(event) else { return [.key(event, .down)] }
        return [.key(event, .down), .key(event, .character)]
    }

    private static func types(_ event: NSEvent) -> Bool {
        guard !event.modifierFlags.contains(.command), let scalar = event.characters?.unicodeScalars.first else { return false }
        // AppKit's numbers for the arrows and function keys.
        return !(0xF700...0xF8FF).contains(scalar.value)
    }

    // MARK: Moving in a text

    /// What Chromium leaves to a Mac's window: the keys that go to the end of a line or a text, which it
    /// does in its own views but not in a page without one.
    private static let moves: [String: (from: String, to: String, by: String, deletes: Bool)] = [
        "moveToLeftEndOfLine:": ("move", "left", "lineboundary", false),
        "moveToRightEndOfLine:": ("move", "right", "lineboundary", false),
        "moveToLeftEndOfLineAndModifySelection:": ("extend", "left", "lineboundary", false),
        "moveToRightEndOfLineAndModifySelection:": ("extend", "right", "lineboundary", false),
        "moveToBeginningOfLine:": ("move", "backward", "lineboundary", false),
        "moveToEndOfLine:": ("move", "forward", "lineboundary", false),
        "moveToBeginningOfLineAndModifySelection:": ("extend", "backward", "lineboundary", false),
        "moveToEndOfLineAndModifySelection:": ("extend", "forward", "lineboundary", false),
        "moveToBeginningOfParagraph:": ("move", "backward", "lineboundary", false),
        "moveToEndOfParagraph:": ("move", "forward", "lineboundary", false),
        "moveToBeginningOfDocument:": ("move", "backward", "documentboundary", false),
        "moveToEndOfDocument:": ("move", "forward", "documentboundary", false),
        "moveToBeginningOfDocumentAndModifySelection:": ("extend", "backward", "documentboundary", false),
        "moveToEndOfDocumentAndModifySelection:": ("extend", "forward", "documentboundary", false),
        "deleteToBeginningOfLine:": ("extend", "backward", "lineboundary", true),
        "deleteToEndOfLine:": ("extend", "forward", "lineboundary", true),
        "deleteToEndOfParagraph:": ("extend", "forward", "lineboundary", true),
    ]

    private static func moved(by command: Selector?) -> [FXPageInput] {
        guard let command, let move = moves[NSStringFromSelector(command)] else { return [] }
        let script = "getSelection().modify('\(move.from)', '\(move.to)', '\(move.by)');"
        return [.run(move.deletes ? script + "document.execCommand('delete');" : script)]
    }
}
