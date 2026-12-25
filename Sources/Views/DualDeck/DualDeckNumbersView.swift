import AppKit
import Combine

/// A deck's tempo, and its time with what is left of it. The tempo is at the window's middle, as in DJ
/// software, so the two are near each other to compare; deck B's numbers are the other way round. Under
/// the pointer the tempo has the buttons that halve and double it, which the rate fader has in a deck window.
final class DualDeckNumbersView: DeckModelView {
    /// The room for each; the deck's status line has what is between.
    static let tempoWidth: CGFloat = 96
    static let timeWidth: CGFloat = 104
    private static let gap: CGFloat = 5
    private static let stepSize = NSSize(width: 18, height: 14)

    private let player: PlayerViewModel
    private let rateFader: DeckRateFaderView
    private let isMirrored: Bool

    let tempoLabel = DeckPassiveLabel(font: .monospacedSystemFont(ofSize: 15, weight: .bold), color: .white)
    private let unitLabel = DeckPassiveLabel("BPM", font: .monospacedSystemFont(ofSize: 8, weight: .semibold),
                                             color: .white.withAlphaComponent(0.4))
    let timeLabel = DeckPassiveLabel(font: .monospacedSystemFont(ofSize: 14, weight: .semibold),
                                     color: .white.withAlphaComponent(0.85))
    let remainingLabel = DeckPassiveLabel(font: .monospacedSystemFont(ofSize: 10, weight: .medium),
                                          color: .white.withAlphaComponent(0.4))

    let tempoHoverArea = DeckHoverAreaView()
    let halveTempoButton = DeckTempoStepButton(text: "/2", help: "Halve the tempo")
    let doubleTempoButton = DeckTempoStepButton(text: "×2", help: "Double the tempo")

    init(player: PlayerViewModel, rateFader: DeckRateFaderView, isMirrored: Bool) {
        self.player = player
        self.rateFader = rateFader
        self.isMirrored = isMirrored
        super.init(frame: .zero)
        halveTempoButton.onPress = { [weak rateFader] in rateFader?.onStepTempo(false) }
        doubleTempoButton.onPress = { [weak rateFader] in rateFader?.onStepTempo(true) }
        [halveTempoButton, doubleTempoButton].forEach(tempoHoverArea.addSubview)
        tempoHoverArea.onHoverChange = { [weak self] _ in self?.reconcile() }
        [tempoHoverArea, tempoLabel, unitLabel, timeLabel, remainingLabel].forEach(addSubview)
        observe(rateFader.$shownBPM)
        observe(rateFader.$shownTempoSteps)
        observe(player.$durationSeconds)
        player.playbackClock.changes.sink { [weak self] in self?.updateTime() }.store(in: &subscriptions)
        reconcile()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Only the tempo buttons take clicks.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    override func reconcile() {
        super.reconcile()
        setText(rateFader.shownBPM, of: tempoLabel)
        let steps = tempoHoverArea.isHovering ? rateFader.shownTempoSteps : nil
        unitLabel.isHidden = rateFader.shownBPM.isEmpty || steps != nil
        for (button, isEnabled) in [(halveTempoButton, steps?.halve), (doubleTempoButton, steps?.double)] {
            button.isHidden = isEnabled == nil
            button.isEnabled = isEnabled == true
        }
        updateTime()
    }

    private func updateTime() {
        let now = player.playbackClock.seconds
        let duration = player.durationSeconds
        setText(TimeFormatter.format(seconds: now), of: timeLabel)
        setText(duration.isFinite && duration > 0 ? "-" + TimeFormatter.format(seconds: max(0, duration - now)) : "",
                of: remainingLabel)
    }

    /// Only a changed text lays the line out again: the time comes with every step of the playback clock.
    private func setText(_ text: String, of label: DeckPassiveLabel) {
        guard label.stringValue != text else { return }
        label.stringValue = text
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let middle = bounds.midY
        // Smaller text sits on the larger one's baseline.
        func place(_ large: DeckPassiveLabel, x: CGFloat, _ small: DeckPassiveLabel, x smallX: CGFloat) {
            let size = large.textSize, detail = small.textSize
            let top = middle - size.height / 2
            placeLabel(large, textRect: NSRect(x: x, y: top, width: size.width, height: size.height))
            placeLabel(small, textRect: NSRect(x: smallX, y: top + large.firstBaselineOffsetFromTop - small.firstBaselineOffsetFromTop,
                                               width: detail.width, height: detail.height))
        }

        let tempo = tempoLabel.textSize.width, unit = unitLabel.textSize.width
        let tempoX = isMirrored ? 0 : bounds.width - tempo
        /// Where something of a width goes beside the tempo, on its outer side.
        func beside(_ width: CGFloat) -> CGFloat { isMirrored ? tempo + Self.gap : tempoX - Self.gap - width }
        place(tempoLabel, x: tempoX, unitLabel, x: beside(unit))

        let time = timeLabel.textSize.width, remaining = remainingLabel.textSize.width
        let timeX = isMirrored ? bounds.width - time - (remainingLabel.stringValue.isEmpty ? 0 : Self.gap + remaining) : 0
        place(timeLabel, x: timeX, remainingLabel, x: timeX + time + Self.gap)

        let step = Self.stepSize, areaHeight = min(bounds.height, DualDeckLayout.numbersHeight)
        tempoHoverArea.frame = NSRect(x: isMirrored ? 0 : bounds.width - Self.tempoWidth, y: middle - areaHeight / 2,
                                      width: Self.tempoWidth, height: areaHeight)
        let stepsX = beside(step.width * 2 + 2) - tempoHoverArea.frame.minX
        for (index, button) in [halveTempoButton, doubleTempoButton].enumerated() {
            button.place(in: NSRect(x: stepsX + CGFloat(index) * (step.width + 2), y: (areaHeight - step.height) / 2,
                                    width: step.width, height: step.height))
        }
    }
}
