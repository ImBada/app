import XCTest

/// Browser Source's settings: the address that is typed, and the page they make.
final class FXWebPageTests: XCTestCase {
    private func effect(_ parameters: [String: FXValue] = [:], enabled: Bool = true, mix: Float = 1) -> FXInstance {
        FXInstance(.browserSource, enabled: enabled, mix: mix,
                   parameters: ["page": .text("https://example.com/")].merging(parameters) { $1 })
    }

    // MARK: Addresses

    func testTypedAddressesBecomeWholeOnes() {
        let home = NSHomeDirectory()
        for (typed, address) in [
            ("", ""), ("  \n", ""),
            ("example.com", "https://example.com"),
            (" example.com/chat?id=1#a ", "https://example.com/chat?id=1#a"),
            ("http://example.com/chat", "http://example.com/chat"),
            ("https://chat.example/overlay", "https://chat.example/overlay"),
            ("/Users/me/A title.html", "file:///Users/me/A%20title.html"),
            ("~/Visuals/title.html", URL(fileURLWithPath: home + "/Visuals/title.html").absoluteString),
            ("file:///Users/me/title.html?color=red", "file:///Users/me/title.html?color=red"),
        ] {
            XCTAssertEqual(FXWebPage.address(from: typed), address, typed)
        }
        for typed in ["not an address", "file://", "javascript:alert(1)", "vjdeck"] {
            XCTAssertNil(FXWebPage.address(from: typed), typed)
        }
    }

    /// The short form that the window shows is the same address again once typed.
    func testShownAddressesAreShortAndComeBack() {
        let file = URL(fileURLWithPath: NSHomeDirectory() + "/Visuals/A title.html").absoluteString
        for (address, shown) in [
            ("", ""), ("https://example.com/chat", "example.com/chat"), (file, "~/Visuals/A title.html"),
            // Without its scheme it would be another address.
            ("http://example.com/chat", "http://example.com/chat"),
            ("file:///Users/me/title.html?color=red", "file:///Users/me/title.html?color=red"),
        ] {
            XCTAssertEqual(FXWebPage.shown(address), shown)
            XCTAssertEqual(FXWebPage.address(from: FXWebPage.shown(address)), address)
        }
    }

    // MARK: The page

    func testTheSettingsMakeThePage() throws {
        XCTAssertTrue(FXChain([FXInstance(.browserSource)]).pages.isEmpty, "no address yet")
        let plain = effect()
        let use = try XCTUnwrap(FXChain([plain]).pages.first)
        XCTAssertEqual(use.page, FXWebPage(address: "https://example.com/", width: 1920, height: 1080, owner: plain.id),
                       "it loads anew when it turns on")
        XCTAssertFalse(use.page.showsScrollBars)
        XCTAssertEqual(use.effect, plain.id)
        XCTAssertTrue(use.isOn)
        XCTAssertFalse(use.hasSound)

        let set = effect(["pageSize": .point(SIMD2(480, 720)), "transparent": .toggle(false),
                          "scrollBars": .toggle(true), "css": .text("p {}"),
                          "sound": .toggle(true), "turningOn": .dropdown("Keep running")], enabled: false)
        let other = try XCTUnwrap(FXChain([set]).pages.first, "also while it is off")
        XCTAssertEqual(other.page, FXWebPage(address: "https://example.com/", width: 480, height: 720, isTransparent: false,
                                             showsScrollBars: true, css: "p {}"))
        XCTAssertFalse(other.isOn)
        XCTAssertTrue(other.hasSound)
    }

    func testSizesAreWholePixelsInRange() throws {
        for (size, expected) in [(SIMD2<Float>(1, 99_999), [64, 3840]), (SIMD2(800.4, 599.5), [800, 600]),
                                 (SIMD2(.nan, 100), [1920, 1080]), (SIMD2(.infinity, 100), [1920, 1080])] {
            let page = try XCTUnwrap(FXChain([effect(["pageSize": .point(size)])]).pages.first).page
            XCTAssertEqual([page.width, page.height], expected)
        }
    }

    func testAStepRunsOnceItHasAnAddress() throws {
        XCTAssertTrue(FXChain([FXInstance(.browserSource)]).steps.isEmpty)
        XCTAssertFalse(FXChain([FXInstance(.browserSource)]).drawsAlone)
        let shown = effect(["size": .slider(0.5), "pageSize": .point(SIMD2(800, 600))])
        let chain = FXChain([shown])
        XCTAssertTrue(chain.showsPages)
        XCTAssertTrue(chain.drawsAlone)
        XCTAssertFalse(chain.isAnimated, "a page that stands still draws nothing anew")
        XCTAssertEqual(chain.steps[0].page, FXChain.Step.Page(id: shown.id, size: SIMD2(800, 600), scale: 0.5))
        XCTAssertFalse(FXChain([effect(enabled: false)]).showsPages)

        // The page is drawn for the largest that an automation makes it.
        var moving = shown
        moving.automations[.parameter("size")] = FXAutomation(shape: .wave, depth: 1)
        let scale = try XCTUnwrap(FXChain([moving]).steps.first?.page).scale
        XCTAssertGreaterThan(scale, 0.6)
        XCTAssertLessThanOrEqual(scale, 2)
    }

    /// The preset's "(edited)" and the autosave go by this.
    func testAnotherAddressOrCSSIsAnotherContent() throws {
        let base = effect(["css": .text("a")])
        func changed(_ id: String, _ value: FXValue) -> Bool {
            var other = base
            other.parameters[id] = value
            return !base.hasSameContent(as: other)
        }
        XCTAssertTrue(changed("page", .text("https://example.com/2")))
        XCTAssertTrue(changed("css", .text("b")))
        XCTAssertTrue(changed("scrollBars", .toggle(true)))
        XCTAssertTrue(changed("pageSize", .point(SIMD2(800, 600))))
        XCTAssertFalse(changed("pageSize", .point(SIMD2(1920, 1080))))
        let stored = try JSONDecoder().decode(FXInstance.self, from: JSONEncoder().encode(base))
        XCTAssertTrue(base.hasSameContent(as: stored))
        XCTAssertEqual(FXChain([stored]).pages, FXChain([base]).pages)
    }

    func testNothingOnThePageItselfIsMappedOrMovesWithTheBeat() {
        func target(_ control: FXControl) -> FXMappingTarget {
            FXMappingTarget(scope: .master, kindID: "browser-source", number: 1, control: control)
        }
        for id in ["page", "pageSize", "css"] {
            XCTAssertNil(target(.parameter(id)).role, id)
            XCTAssertFalse(FXDefinition.browserSource.canAutomate(.parameter(id)), id)
        }
        XCTAssertNotNil(target(.parameter("size")).role)
        XCTAssertNotNil(target(.axis("place", .x)).role)
        XCTAssertTrue(FXDefinition.browserSource.canAutomate(.axis("place", .x)))
    }

    func testTheScriptCarriesTheCSS() throws {
        var page = FXWebPage(address: "https://example.com/", width: 800, height: 600, css: "p::after { content: \"</style>\\\"\"; }\n")
        XCTAssertTrue(page.script.contains("background: transparent !important"))
        page.isTransparent = false
        page.showsScrollBars = true
        XCTAssertFalse(page.script.contains("background: transparent"))
        XCTAssertEqual(try styles(of: page), ["", page.css, ""])
    }

    func testScrollBarsAreHiddenOnThePageAndInItsFrames() throws {
        var page = FXWebPage(address: "https://example.com/", width: 800, height: 600, isTransparent: false, css: "p {}")
        let hidden = "* { scrollbar-width: none !important; }\n"
        XCTAssertEqual(try styles(of: page), [hidden, "p {}", hidden], "apart from the CSS, which may begin with an @import")
        page.isTransparent = true
        XCTAssertEqual(try styles(of: page)[2], hidden, "a frame keeps its background")
    }

    /// What the script adds to the page by itself and as its CSS, and to each frame on it.
    private func styles(of page: FXWebPage) throws -> [String] {
        let script = page.script
        // As JSON texts, which are JavaScript's too.
        let start = try XCTUnwrap(script.range(of: "})(", options: .backwards)).upperBound
        let end = try XCTUnwrap(script.range(of: ");", options: .backwards)).lowerBound
        return try JSONDecoder().decode([String].self, from: Data("[\(script[start..<end])]".utf8))
    }
}
