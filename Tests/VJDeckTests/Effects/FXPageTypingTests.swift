import AppKit
import XCTest

/// What a page is told about the keys that are pressed on it. The sequences are those of the Korean
/// 2-Set, Japanese and US input sources.
final class FXPageTypingTests: XCTestCase {
    private var typing = FXPageTyping()

    static func said(_ input: FXPageInput) -> String {
        switch input {
        case .mouse(let event, let point): "mouse \(event.type.rawValue) \(Int(point.x)) \(Int(point.y))"
        case .scroll(_, let point): "scroll \(Int(point.x)) \(Int(point.y))"
        case .key(_, let phase): "\(phase)"
        case .insert(let text): "insert \(text)"
        case .compose(let text, let selection): "compose \(text) \(selection.location)"
        case .finishComposing: "finish"
        case .cancelComposing: "cancel"
        case .edit(let edit): "\(edit)"
        case .run(let script): script
        }
    }

    /// A key, and what AppKit says while it handles it.
    private func press(_ characters: String = "", code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = [],
                       says: (inout FXPageTyping) -> [FXPageInput] = { _ in [] }) throws -> [String] {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                                   context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                                   isARepeat: false, keyCode: code))
        typing.beginKey()
        XCTAssertTrue(says(&typing).isEmpty, "not before the whole key is known")
        return typing.endKey(event).map(Self.said)
    }

    private func compose(_ text: String) -> (inout FXPageTyping) -> [FXPageInput] {
        { $0.compose(text, selection: NSRange(location: (text as NSString).length, length: 0)) }
    }

    func testALetterIsAKeyThatTypes() throws {
        XCTAssertEqual(try press("a") { $0.insert("a") }, ["down", "character"])
        XCTAssertEqual(try press("\r") { $0.perform(#selector(NSResponder.insertNewline(_:))); return [] }, ["down", "character"])
        XCTAssertEqual(try press("\u{7F}") { $0.perform(#selector(NSResponder.deleteBackward(_:))); return [] }, ["down", "character"])
    }

    func testArrowsAndCommandsTypeNothing() throws {
        XCTAssertEqual(try press("\u{F702}") { $0.perform(#selector(NSResponder.moveLeft(_:))); return [] }, ["down"])
        XCTAssertEqual(try press("b", .command), ["down"])
        XCTAssertEqual(try press(""), ["down"], "a dead key")
    }

    /// The space bar and the comma type wider signs with a Japanese or Chinese input source.
    func testAnInputMethodThatTypesAnotherSignThanTheKeys() throws {
        XCTAssertEqual(try press(" ") { $0.insert("\u{3000}") }, ["down", "insert \u{3000}"])
        XCTAssertEqual(try press(",") { $0.insert("，") }, ["down", "insert ，"])
    }

    func testKoreanSyllables() throws {
        XCTAssertEqual(try press("ㅎ", says: compose("ㅎ")), ["compose ㅎ 1"])
        XCTAssertEqual(try press("ㅏ", says: compose("하")), ["compose 하 1"])
        XCTAssertEqual(try press("ㄴ", says: compose("한")), ["compose 한 1"])
        XCTAssertEqual(typing.markedRange, NSRange(location: 0, length: 1))
        XCTAssertEqual(try press("ㄱ") { _ = $0.insert("한"); return self.compose("ㄱ")(&$0) }, ["insert 한", "compose ㄱ 1"])
        XCTAssertEqual(try press("ㅡ", says: compose("그")), ["compose 그 1"])
        XCTAssertEqual(try press("ㄹ", says: compose("글")), ["compose 글 1"])
        XCTAssertEqual(try press(" ") { _ = $0.insert("글"); return $0.insert(" ") }, ["insert 글 "])
        XCTAssertFalse(typing.isComposing)
        XCTAssertEqual(typing.markedRange.location, NSNotFound)
        XCTAssertEqual(try press("a") { $0.insert("a") }, ["down", "character"])
    }

    /// The final consonant goes over to the next syllable: 한 + ㅏ = 하나.
    func testAConsonantThatMovesOn() throws {
        _ = try press("ㄴ", says: compose("한"))
        XCTAssertEqual(try press("ㅏ") { _ = $0.insert("하"); return self.compose("나")(&$0) }, ["insert 하", "compose 나 1"])
    }

    func testDeletingWithinASyllable() throws {
        _ = try press("ㅏ", says: compose("하"))
        XCTAssertEqual(try press("\u{7F}", says: compose("ㅎ")), ["compose ㅎ 1"])
        XCTAssertEqual(try press("\u{7F}", says: compose("")), ["cancel"], "and no letter before it goes")
        XCTAssertEqual(try press("\u{7F}") { $0.perform(#selector(NSResponder.deleteBackward(_:))); return [] }, ["down", "character"])
    }

    func testAKeyThatEndsASyllableAlsoDoesItsOwnWork() throws {
        _ = try press("ㄹ", says: compose("글"))
        XCTAssertEqual(try press("\r") { _ = $0.insert("글"); $0.perform(#selector(NSResponder.insertNewline(_:))); return [] },
                       ["insert 글", "down", "character"])
        _ = try press("ㄹ", says: compose("글"))
        XCTAssertEqual(try press("\u{F702}") { _ = $0.finish(); $0.perform(#selector(NSResponder.moveLeft(_:))); return [] },
                       ["finish", "down"])
    }

    /// Japanese takes Return for itself while it is composing.
    func testReturnThatOnlyEndsTheComposition() throws {
        _ = try press("n", says: compose("日本"))
        XCTAssertEqual(try press("\r") { $0.insert("日本") }, ["insert 日本"])
    }

    func testAKeyThatTheInputMethodKeepsForItself() throws {
        _ = try press("n", says: compose("日本"))
        XCTAssertEqual(try press("\u{F701}"), [], "it moves in its own list")
        XCTAssertTrue(typing.isComposing)
    }

    func testTextFromElsewhereCountsAtOnce() {
        XCTAssertEqual(typing.insert("🎛️").map(Self.said), ["insert 🎛️"])
        XCTAssertEqual(typing.compose("ab", selection: NSRange(location: 1, length: 0)).map(Self.said), ["compose ab 1"])
        XCTAssertEqual(typing.finish().map(Self.said), ["finish"])
        XCTAssertEqual(typing.finish().map(Self.said), [], "nothing is left to finish")
        _ = typing.compose("ab", selection: NSRange(location: 1, length: 0))
        XCTAssertEqual(typing.compose("", selection: NSRange()).map(Self.said), ["cancel"])
        XCTAssertEqual(typing.compose("", selection: NSRange()).map(Self.said), [])
    }

    func testMovingToTheEndOfALine() throws {
        XCTAssertEqual(try press("\u{F702}", .command) { $0.perform(#selector(NSResponder.moveToLeftEndOfLine(_:))); return [] },
                       ["down", "getSelection().modify('move', 'left', 'lineboundary');"])
        XCTAssertEqual(try press("\u{7F}", .command) { $0.perform(#selector(NSResponder.deleteToBeginningOfLine(_:))); return [] },
                       ["down", "getSelection().modify('extend', 'backward', 'lineboundary');document.execCommand('delete');"])
        XCTAssertEqual(try press("\u{F700}", [.command, .shift]) {
            $0.perform(#selector(NSResponder.moveToBeginningOfDocumentAndModifySelection(_:))); return []
        }, ["down", "getSelection().modify('extend', 'backward', 'documentboundary');"])
    }
}
