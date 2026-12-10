import XCTest
@testable import VJDeck

@MainActor
final class DeckLayoutTests: XCTestCase {
    private func layout(_ width: CGFloat, _ height: CGFloat, panelHeight: CGFloat? = nil, reveal: CGFloat = 0,
                        still: Bool = false, pdf: Bool = false) -> DeckLayout {
        DeckLayout(size: NSSize(width: width, height: height), panelHeight: panelHeight, revealHeight: reveal,
                   isStillImage: still, isPDF: pdf, scale: 2)
    }

    func testVideoFillsTheHeightAndThePanelStacksItsRowsBesideIt() {
        let deck = layout(712, 164)
        XCTAssertEqual(deck.video, NSRect(x: 10, y: 10, width: 256, height: 144))
        XCTAssertEqual(deck.titleRow, NSRect(x: 276, y: 10, width: 426, height: 26))
        XCTAssertEqual(deck.scene, NSRect(x: 276, y: 41, width: 378, height: 45))
        XCTAssertEqual(deck.waveform, NSRect(x: 0, y: 0, width: 378, height: 45))
        XCTAssertEqual(deck.overviewBar, NSRect(x: 276, y: 91, width: 378, height: DeckOverviewBarView.height))
        XCTAssertEqual(deck.statusLine.minY, deck.overviewBar.maxY + 5)
        XCTAssertEqual(deck.controlsRow, NSRect(x: 276, y: 128, width: 378, height: 26))
        XCTAssertEqual(deck.rateFader, NSRect(x: 664, y: 41, width: 38, height: 113))
        XCTAssertEqual(deck.videoWidth, 256)
    }

    func testWideDeckCentersTheVideoAndTheWaveformStopsAtItsTallest() {
        let deck = layout(900, 500)
        XCTAssertEqual(deck.video.width, 396)
        XCTAssertEqual(deck.video.midY, 250)
        XCTAssertEqual(deck.waveform.height, DeckWaveformStripView.maximumHeight)
        XCTAssertEqual(deck.waveform.midY, deck.scene.height / 2)
    }

    func testStillImageDropsTheTimelineAndKeepsRoomForItsControls() {
        let video = layout(578, 300)
        let still = layout(578, 300, still: true)
        let pdf = layout(578, 300, still: true, pdf: true)
        XCTAssertEqual(still.controlsRow.minY, still.scene.maxY + 5)
        XCTAssertEqual(still.controlsRow.maxY, 290)
        for deck in [still, pdf] {
            XCTAssertLessThan(deck.video.width, video.video.width)
            XCTAssertEqual(deck.video.maxX + 10, deck.scene.minX)
        }
        XCTAssertGreaterThanOrEqual(still.scene.width, DeckStillImageControlsView.minimumWidth)
        XCTAssertGreaterThanOrEqual(pdf.controlsRow.width, DeckControlsRowView.minimumWidth(isPDF: true))
    }

    func testHeldPanelLeavesTheGrowingWindowToTheHotCueRow() {
        let resting = layout(712, 164)
        let growing = layout(712, 184, panelHeight: 144, reveal: 20)
        XCTAssertEqual(growing.video, resting.video)
        XCTAssertEqual(growing.controlsRow, resting.controlsRow)
        XCTAssertEqual(growing.hotCues, NSRect(x: 10, y: 154, width: 692, height: 20))
    }

    func testTooShortForTheWaveformOverflowsCenteredOnTheRow() {
        let deck = layout(578, 132)
        XCTAssertEqual(deck.scene.height, DeckWaveformStripView.minimumHeight)
        XCTAssertEqual(deck.titleRow.minY, 9)
        XCTAssertEqual(deck.controlsRow.maxY, 123)
        XCTAssertEqual(deck.video.midY, 66)
    }

    func testEdgesLandOnDevicePixels() {
        let deck = layout(701, 400)
        for rect in [deck.video, deck.titleRow, deck.scene, deck.controlsRow, deck.rateFader] {
            for edge in [rect.minX, rect.maxX, rect.minY, rect.maxY] {
                XCTAssertEqual((edge * 2).rounded(), edge * 2, "\(rect)")
            }
        }
        XCTAssertEqual(deck.videoWidth, 681 * 0.45, accuracy: 0.001)
    }
}
