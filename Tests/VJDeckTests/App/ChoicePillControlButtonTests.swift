import AppKit
import XCTest

@MainActor
final class ChoicePillControlButtonTests: XCTestCase {
    override func setUp() {
        super.setUp()
        // Menu items send their actions through it.
        _ = NSApplication.shared
    }

    private func makePill(name: String? = nil, selection: Int = 0,
                          onSelect: @escaping (Int) -> Void = { _ in }) -> ChoicePillControlButton<Int> {
        ChoicePillControlButton(name: name, choices: [0, 1, 16], title: { $0 == 0 ? "Off" : "\($0) beats" },
                                menuTitle: { "\($0) in the menu" }, selection: selection, help: "Length", height: 22,
                                onSelect: onSelect)
    }

    /// The menu has every choice in its menu title, the current one checked, and choosing reports it.
    func testTheMenuListsTheChoicesAndReportsTheChosenOne() throws {
        var chosen: [Int] = []
        let pill = makePill(selection: 1) { chosen.append($0) }
        XCTAssertEqual(pill.toolTip, "Length")
        var menu = pill.makeMenu()
        XCTAssertEqual(menu.items.map(\.title), ["0 in the menu", "1 in the menu", "16 in the menu"])
        XCTAssertEqual(menu.items.map(\.state), [.off, .on, .off])

        menu.performActionForItem(at: 2)
        XCTAssertEqual(chosen, [16])
        XCTAssertEqual(pill.selection, 1, "Its owner sets what it shows")
        pill.selection = 16
        menu = pill.makeMenu()
        XCTAssertEqual(menu.items.map(\.state), [.off, .off, .on])
    }

    /// As wide as its longest choice, whichever is shown, and wider with a name before it.
    func testItsWidthHoldsStill() {
        let short = makePill(selection: 0), long = makePill(selection: 16)
        XCTAssertEqual(short.size, long.size)
        XCTAssertEqual(short.size.height, 22)
        XCTAssertGreaterThan(makePill(name: "Fade").size.width, short.size.width + 20)
    }

    /// A quiet fill at rest, also while disabled, and no border: it can't be mapped.
    func testItKeepsItsFillAndHasNoBorder() {
        let pill = makePill()
        XCTAssertEqual(pill.fillColor.alphaComponent, ToolbarButtonLook.pillFillAlpha, accuracy: 0.001)
        XCTAssertEqual(pill.borderWidth, 0)
        pill.isEnabled = false
        XCTAssertEqual(pill.fillColor.alphaComponent, ToolbarButtonLook.pillFillAlpha, accuracy: 0.001)
        XCTAssertEqual(pill.alphaValue, 1)
    }
}
