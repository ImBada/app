import XCTest

@MainActor
final class EffectsViewModelTests: XCTestCase {
    func testEditsPublishToSelectedDeckAndPreserveIdentity() throws {
        let first = PlayerViewModel()
        let second = PlayerViewModel()
        defer { first.cleanup(); second.cleanup() }
        let master = MasterOutputViewModel()
        let model = EffectsViewModel(master: master)
        model.updateDecks([3: second, 1: first])
        XCTAssertEqual(model.targets, [.deck(1), .deck(3), .master])
        model.select(.deck(3))
        let firstVersion = first.fxChain.version
        let masterVersion = master.fxChain.version
        var last = second.fxChain.version
        func check(_ file: StaticString = #filePath, _ line: UInt = #line) {
            XCTAssertGreaterThan(second.fxChain.version, last, file: file, line: line)
            last = second.fxChain.version
            XCTAssertEqual(model.chain.version, last, file: file, line: line)
            XCTAssertEqual(first.fxChain.version, firstVersion, file: file, line: line)
            XCTAssertEqual(master.renderSnapshot().fxChain.version, masterVersion, file: file, line: line)
        }

        let a = model.add(.invert)
        check()
        XCTAssertTrue(first.frameOutput.copyDeckFrame(at: 1, presentationTime: 1).fxOutput == nil)
        XCTAssertNotNil(second.frameOutput.copyDeckFrame(at: 1, presentationTime: 1).fxOutput)
        model.update(a) { $0.enabled = false }
        check()
        XCTAssertFalse(second.hasActiveFX)
        model.update(a) { $0.mix = 0.375 }
        check()
        XCTAssertEqual(second.fxChain.effects[0].mix, 0.375)
        model.update(a) { $0.blendMode = .multiply }
        check()
        XCTAssertEqual(second.fxChain.effects[0].blendMode, .multiply)
        let b = model.add(.invert)
        check()
        model.move(a, to: 2)
        check()
        XCTAssertEqual(second.fxChain.effects.map(\.id), [b, a])
        model.move(a, to: 0)
        check()
        XCTAssertEqual(second.fxChain.effects.map(\.id), [a, b])
        model.reset(a)
        check()
        XCTAssertEqual(second.fxChain.effects.first?.id, a)
        XCTAssertEqual(second.fxChain.effects.first?.enabled, true)
        XCTAssertEqual(second.fxChain.effects.first?.mix, 1)
        XCTAssertEqual(second.fxChain.effects.first?.blendMode, .normal)
        model.remove(b)
        check()
        XCTAssertEqual(second.fxChain.effects.map(\.id), [a])
        model.updateDecks([1: first])
        XCTAssertEqual(model.selection, .deck(1))
        XCTAssertEqual(model.targets, [.deck(1), .master])
    }

    func testOnOffCanBeSetByValueForPianoMappings() {
        let master = MasterOutputViewModel()
        let model = EffectsViewModel(master: master)
        let id = model.add(.strobe)
        for on in [true, true, false, false, true] {
            model.update(id) { $0.enabled = on }
            XCTAssertEqual(master.fxChain.effects[0].enabled, on)
            XCTAssertEqual(master.fxChain.steps.map(\.clockID), on ? [id] : [])
        }
    }

    func testMasterParameterResetAndContinuousEditsPublishOnlyValues() {
        let master = MasterOutputViewModel()
        let model = EffectsViewModel(master: master)
        let definition = FXDefinition(id: "test", displayName: "Test", parameters: [
            FXParameter(id: "amount", kind: .slider(range: 0...1, default: 0.25))
        ], fragment: "fxInvert")
        let id = model.add(definition)
        var rebuilds = 0
        var markerChanges = 0
        model.reload = { rebuilds += 1 }
        model.updateMarkers = { markerChanges += 1 }
        var previous = master.renderSnapshot().fxChain.version
        for n in 0...100 {
            model.update(id) { $0.mix = Float(n) / 100 }
            let snapshot = master.renderSnapshot().fxChain
            XCTAssertGreaterThan(snapshot.version, previous)
            XCTAssertEqual(snapshot.effects[0].mix, Float(n) / 100)
            previous = snapshot.version
        }
        XCTAssertEqual(rebuilds, 0)
        XCTAssertEqual(markerChanges, 2)
        model.update(id) { $0.parameters["amount"] = .slider(0.7) }
        let edited = master.renderSnapshot().fxChain
        XCTAssertGreaterThan(edited.version, previous)
        XCTAssertEqual(edited.steps[0].uniforms.parameters.0.x, 0.7)
        model.reset(id, parameter: "amount")
        let reset = master.renderSnapshot().fxChain
        XCTAssertGreaterThan(reset.version, edited.version)
        XCTAssertEqual(reset.steps[0].uniforms.parameters.0.x, 0.25)
        model.toggleDisclosure(id)
        XCTAssertFalse(model.expanded.contains(id))
        XCTAssertEqual(master.renderSnapshot().fxChain.version, reset.version)
    }
}
