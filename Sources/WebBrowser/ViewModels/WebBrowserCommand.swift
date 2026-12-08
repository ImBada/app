import AppKit
import SwiftUI

/// Web Browser window commands with keyboard shortcuts.
enum WebBrowserCommand: Equatable {
    case newTab
    case closeTab
    case focusAddressBar
    case reload
    case back
    case forward
    case previousTab
    case nextTab
    /// ⌘1…⌘8 select that tab; ⌘9 selects the last tab.
    case selectTab(index: Int)
    case bookmarkPage
    case toggleBookmarks
    case toggleHistory
    /// App Settings, opened at the Browser section.
    case openSettings
}

struct WebBrowserShortcut {
    let command: WebBrowserCommand
    let key: Character
    let modifiers: SwiftUI.EventModifiers

    /// One table for both paths: SwiftUI shortcuts (when an app control has focus) and key
    /// equivalents a focused web page left unhandled (forwarded by CEF).
    static let all: [WebBrowserShortcut] = [
        WebBrowserShortcut(command: .newTab, key: "t", modifiers: .command),
        WebBrowserShortcut(command: .closeTab, key: "w", modifiers: .command),
        WebBrowserShortcut(command: .focusAddressBar, key: "l", modifiers: .command),
        WebBrowserShortcut(command: .reload, key: "r", modifiers: .command),
        WebBrowserShortcut(command: .back, key: "[", modifiers: .command),
        WebBrowserShortcut(command: .forward, key: "]", modifiers: .command),
        WebBrowserShortcut(command: .previousTab, key: "[", modifiers: [.command, .shift]),
        WebBrowserShortcut(command: .nextTab, key: "]", modifiers: [.command, .shift]),
        WebBrowserShortcut(command: .bookmarkPage, key: "d", modifiers: .command),
        WebBrowserShortcut(command: .toggleBookmarks, key: "b", modifiers: [.command, .option]),
        WebBrowserShortcut(command: .toggleHistory, key: "y", modifiers: .command),
        WebBrowserShortcut(command: .openSettings, key: ",", modifiers: .command),
    ] + (1...9).map { number in
        WebBrowserShortcut(command: .selectTab(index: number - 1), key: Character("\(number)"), modifiers: .command)
    }

    /// Keys by physical (ANSI) key code, used only when the input source types a non-Latin
    /// letter (e.g. Korean 2-Set reports `ㅇ` for ⌘D). Latin layouts (AZERTY, Dvorak, …) match by the
    /// character typed, so ⌘Z on AZERTY stays Undo rather than becoming the key in the W position.
    private static let ansiKeys: [UInt16: Character] = [
        0x11: "t", 0x0D: "w", 0x25: "l", 0x0F: "r", 0x02: "d", 0x0B: "b", 0x10: "y", 0x21: "[", 0x1E: "]",
        0x12: "1", 0x13: "2", 0x14: "3", 0x15: "4", 0x17: "5", 0x16: "6", 0x1A: "7", 0x1C: "8", 0x19: "9",
        0x2B: ",",
    ]

    /// ⇧ turns the bracket keys into braces on US-style layouts.
    private static let shiftedKeys: [Character: Character] = ["{": "[", "}": "]"]

    /// Built-in, not remappable: a mouse's side buttons (3 = back, 4 = forward) navigate the selected
    /// tab, as in other browsers.
    static func command(forMouseButton buttonNumber: Int) -> WebBrowserCommand? {
        switch buttonNumber {
        case 3: .back
        case 4: .forward
        default: nil
        }
    }

    /// Built-in, not remappable: a swipe event (a mouse's back/forward gesture, or a trackpad
    /// swipe) navigates like Chrome does: positive deltaX (swipe left) goes back.
    static func command(forSwipeDeltaX deltaX: CGFloat) -> WebBrowserCommand? {
        if deltaX > 0.5 { return .back }
        if deltaX < -0.5 { return .forward }
        return nil
    }

    enum MouseNavigationAction: Equatable {
        /// Not a navigation event: the page or control gets it as usual.
        case pass
        /// Consumed without navigating (a side button's press; it navigates on release).
        case consume
        /// Consumed, and the command runs.
        case navigate(WebBrowserCommand)
    }

    /// What the browser window's mouse monitor does with a side-button or swipe event, so one click
    /// or gesture moves exactly one history entry and the page never sees it.
    static func mouseNavigationAction(
        type: NSEvent.EventType,
        buttonNumber: Int,
        deltaX: CGFloat
    ) -> MouseNavigationAction {
        let command: WebBrowserCommand? = switch type {
        case .swipe: command(forSwipeDeltaX: deltaX)
        case .otherMouseDown, .otherMouseUp: command(forMouseButton: buttonNumber)
        default: nil
        }
        guard let command else { return .pass }
        return type == .otherMouseDown ? .consume : .navigate(command)
    }

    static func command(for event: NSEvent) -> WebBrowserCommand? {
        guard event.type == .keyDown else { return nil }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard flags.contains(.command) else { return nil }
        var modifiers: SwiftUI.EventModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }

        guard let key = shortcutKey(for: event, shifted: flags.contains(.shift)) else { return nil }
        return all.first { $0.key == key && $0.modifiers == modifiers }?.command
    }

    private static func shortcutKey(for event: NSEvent, shifted: Bool) -> Character? {
        let typed = event.charactersIgnoringModifiers?.lowercased() ?? ""
        guard typed.count == 1, let character = typed.first else {
            return typed.isEmpty ? ansiKeys[event.keyCode] : nil
        }
        if isNonLatinLetter(character) {
            return ansiKeys[event.keyCode]
        }
        return (shifted ? shiftedKeys[character] : nil) ?? character
    }

    private static func isNonLatinLetter(_ character: Character) -> Bool {
        guard character.isLetter, let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x0041...0x024F, 0x1E00...0x1EFF, 0x2C60...0x2C7F, 0xA720...0xA7FF, 0xFF21...0xFF5A:
            return false // Basic Latin through Latin Extended, and fullwidth Latin
        default:
            return true
        }
    }
}
