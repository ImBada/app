import AppKit
import XCTest

final class WebBrowserCommandTests: XCTestCase {
    private func keyDown(
        _ characters: String,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        type: NSEvent.EventType = .keyDown
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: type,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    func testMapsShortcutsFromTypedCharacters() throws {
        XCTAssertEqual(WebBrowserShortcut.command(for: try keyDown("d", keyCode: 0x02, modifiers: .command)), .bookmarkPage)
        XCTAssertEqual(WebBrowserShortcut.command(for: try keyDown("t", keyCode: 0x11, modifiers: .command)), .newTab)
        XCTAssertEqual(WebBrowserShortcut.command(for: try keyDown("9", keyCode: 0x19, modifiers: .command)), .selectTab(index: 8))
        XCTAssertEqual(
            WebBrowserShortcut.command(for: try keyDown("b", keyCode: 0x0B, modifiers: [.command, .option])),
            .toggleBookmarks
        )
        XCTAssertEqual(WebBrowserShortcut.command(for: try keyDown(",", keyCode: 0x2B, modifiers: .command)), .openSettings)
    }

    func testFallsBackToKeyCodeForNonLatinInputAndShiftedBrackets() throws {
        // Korean 2-Set reports Hangul for the D key.
        XCTAssertEqual(WebBrowserShortcut.command(for: try keyDown("ㅇ", keyCode: 0x02, modifiers: .command)), .bookmarkPage)
        // ⇧ turns `[` into `{` on ANSI layouts.
        XCTAssertEqual(
            WebBrowserShortcut.command(for: try keyDown("{", keyCode: 0x21, modifiers: [.command, .shift])),
            .previousTab
        )
        XCTAssertEqual(WebBrowserShortcut.command(for: try keyDown("[", keyCode: 0x21, modifiers: .command)), .back)
        // Russian ЙЦУКЕН types `б` on the comma key.
        XCTAssertEqual(WebBrowserShortcut.command(for: try keyDown("б", keyCode: 0x2B, modifiers: .command)), .openSettings)
    }

    func testLatinLayoutsMatchByTypedCharacterNotKeyPosition() throws {
        // AZERTY: ⌘Z is typed on the key in the ANSI W position — must stay Undo.
        XCTAssertNil(WebBrowserShortcut.command(for: try keyDown("z", keyCode: 0x0D, modifiers: .command)))
        // AZERTY ⌘W is on the ANSI Z position.
        XCTAssertEqual(WebBrowserShortcut.command(for: try keyDown("w", keyCode: 0x06, modifiers: .command)), .closeTab)
        // Dvorak: ⌘P sits on the ANSI R position, ⌘, on the ANSI W position.
        XCTAssertNil(WebBrowserShortcut.command(for: try keyDown("p", keyCode: 0x0F, modifiers: .command)))
        XCTAssertEqual(WebBrowserShortcut.command(for: try keyDown(",", keyCode: 0x0D, modifiers: .command)), .openSettings)
        // German QWERTZ: ⌘+ is on the ANSI ] position.
        XCTAssertNil(WebBrowserShortcut.command(for: try keyDown("+", keyCode: 0x1E, modifiers: .command)))
        // Braces count as brackets only with ⇧.
        XCTAssertNil(WebBrowserShortcut.command(for: try keyDown("{", keyCode: 0x21, modifiers: .command)))
    }

    func testIgnoresKeysThatAreNotWindowShortcuts() throws {
        XCTAssertNil(WebBrowserShortcut.command(for: try keyDown("q", keyCode: 0x0C, modifiers: .command)))
        XCTAssertNil(WebBrowserShortcut.command(for: try keyDown("d", keyCode: 0x02, modifiers: [])))
        XCTAssertNil(WebBrowserShortcut.command(for: try keyDown("d", keyCode: 0x02, modifiers: [.command, .control])))
        XCTAssertNil(WebBrowserShortcut.command(for: try keyDown("b", keyCode: 0x0B, modifiers: .command)))
        XCTAssertNil(WebBrowserShortcut.command(for: try keyDown("d", keyCode: 0x02, modifiers: .command, type: .keyUp)))
    }

    func testEveryShortcutInTheTableIsRecognized() throws {
        let keyCodes: [Character: UInt16] = [
            "t": 0x11, "w": 0x0D, "l": 0x25, "r": 0x0F, "d": 0x02, "b": 0x0B, "[": 0x21, "]": 0x1E,
            "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "5": 0x17, "6": 0x16, "7": 0x1A, "8": 0x1C, "9": 0x19,
            ",": 0x2B,
        ]
        for shortcut in WebBrowserShortcut.all {
            var flags: NSEvent.ModifierFlags = []
            if shortcut.modifiers.contains(.command) { flags.insert(.command) }
            if shortcut.modifiers.contains(.shift) { flags.insert(.shift) }
            if shortcut.modifiers.contains(.option) { flags.insert(.option) }
            let keyCode = try XCTUnwrap(keyCodes[shortcut.key])
            let event = try keyDown(String(shortcut.key), keyCode: keyCode, modifiers: flags)
            XCTAssertEqual(WebBrowserShortcut.command(for: event), shortcut.command, "\(shortcut.key) \(flags)")
        }
    }
}
