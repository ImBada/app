import XCTest
import AppKit

@MainActor
final class DeckLayoutTests: XCTestCase {
    private func layout(_ width: CGFloat, _ height: CGFloat, panelHeight: CGFloat? = nil, reveal: CGFloat = 0,
                        still: Bool = false, pdf: Bool = false, pages: Int = 1) -> DeckLayout {
        DeckLayout(size: NSSize(width: width, height: height), panelHeight: panelHeight, revealHeight: reveal,
                   isStillImage: still, isPDF: pdf, pdfPageCount: pages, scale: 2)
    }

    func testVideoFillsTheHeightAndThePanelStacksItsRowsBesideIt() {
        let deck = layout(712, 164)
        XCTAssertEqual(deck.video, NSRect(x: 8, y: 8, width: 263, height: 148))
        XCTAssertEqual(deck.titleRow, NSRect(x: 281, y: 8, width: 423, height: 26))
        XCTAssertEqual(deck.scene, NSRect(x: 281, y: 39, width: 375, height: 49))
        XCTAssertEqual(deck.waveform, NSRect(x: 0, y: 0, width: 375, height: 49))
        XCTAssertEqual(deck.overviewBar, NSRect(x: 281, y: 93, width: 375, height: DeckOverviewBarView.height))
        XCTAssertEqual(deck.statusLine.minY, deck.overviewBar.maxY + 5)
        XCTAssertEqual(deck.controlsRow, NSRect(x: 281, y: 130, width: 375, height: 26))
        XCTAssertEqual(deck.rateFader, NSRect(x: 666, y: 39, width: 38, height: 117))
        XCTAssertEqual(deck.videoWidth, 148 * 16 / 9, accuracy: 0.001)
    }

    func testWideDeckCentersTheVideoAndTheWaveformStopsAtItsTallest() {
        let deck = layout(900, 500)
        XCTAssertEqual(deck.video.width, 398)
        XCTAssertEqual(deck.video.midY, 250)
        XCTAssertEqual(deck.waveform.height, DeckWaveformStripView.maximumHeight)
        XCTAssertEqual(deck.waveform.midY, deck.scene.height / 2)
    }

    func testStillImageDropsTheTimelineAndKeepsRoomForItsControls() {
        let video = layout(578, 300)
        let still = layout(578, 300, still: true)
        let pdf = layout(578, 300, still: true, pdf: true)
        XCTAssertEqual(still.controlsRow.minY, still.scene.maxY + 5)
        XCTAssertEqual(still.controlsRow.maxY, 292)
        for deck in [still, pdf] {
            XCTAssertLessThan(deck.video.width, video.video.width)
            XCTAssertEqual(deck.video.maxX + 10, deck.scene.minX)
        }
        XCTAssertGreaterThanOrEqual(still.scene.width, DeckStillImageControlsView.minimumWidth)
        XCTAssertGreaterThanOrEqual(pdf.controlsRow.width, DeckControlsRowView.minimumWidth(isPDF: true))
        // A video's controls row, with Effects in it, fits the narrowest deck too.
        XCTAssertGreaterThanOrEqual(video.controlsRow.width, DeckControlsRowView.minimumWidth(isPDF: false, isStillImage: false))

        // A long PDF's page number "100/100" takes more room, which its controls row keeps.
        XCTAssertGreaterThan(DeckControlsRowView.pageLabelWidth(pageCount: 100), 36)
        XCTAssertEqual(DeckControlsRowView.pageLabelWidth(pageCount: 99), 36)
        for width in [578, 680] as [CGFloat] {
            let long = layout(width, 300, still: true, pdf: true, pages: 100)
            XCTAssertGreaterThanOrEqual(long.controlsRow.width,
                                        DeckControlsRowView.minimumWidth(isPDF: true, pdfPageCount: 100), "\(width)")
        }
    }

    func testHeldPanelLeavesTheGrowingWindowToTheHotCueRow() {
        let resting = layout(712, 164)
        let growing = layout(712, 184, panelHeight: 148, reveal: 20)
        XCTAssertEqual(growing.video, resting.video)
        XCTAssertEqual(growing.controlsRow, resting.controlsRow)
        XCTAssertEqual(growing.hotCues, NSRect(x: 8, y: 156, width: 696, height: 20))
    }

    func testTooShortForTheWaveformOverflowsCenteredOnTheRow() {
        let deck = layout(578, 128)
        XCTAssertEqual(deck.scene.height, DeckWaveformStripView.minimumHeight)
        XCTAssertEqual(deck.titleRow.minY, 7)
        XCTAssertEqual(deck.controlsRow.maxY, 121)
        XCTAssertEqual(deck.video.midY, 64)
    }

    func testEdgesLandOnDevicePixels() {
        let deck = layout(701, 400)
        for rect in [deck.video, deck.titleRow, deck.scene, deck.controlsRow, deck.rateFader] {
            for edge in [rect.minX, rect.maxX, rect.minY, rect.maxY] {
                XCTAssertEqual((edge * 2).rounded(), edge * 2, "\(rect)")
            }
        }
        XCTAssertEqual(deck.videoWidth, 685 * 0.45, accuracy: 0.001)
    }
}
