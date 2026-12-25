import AppKit
import Combine

/// The line under the overview bar: elapsed time, a status in the middle and the duration.
///
/// Only the elapsed time follows playback, and its text is set only when the shown second changes.
final class DeckStatusLineView: NSView {
    static let font = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
    /// The height SwiftUI gave one line of the font: a label's fitting height (13 points).
    static let height: CGFloat = {
        let label = NSTextField(labelWithString: "0")
        label.font = font
        return label.fittingSize.height
    }()
    private static let spacing: CGFloat = 8

    private let player: PlayerViewModel
    /// Nil for a mini deck, which has no Auto Sync.
    private let sync: SyncViewModel?
    private var subscriptions: Set<AnyCancellable> = []
    private var needsReconcile = false

    /// What the middle of the line says, in order of precedence.
    enum Status: Equatable {
        case syncError(String)
        case inputWarning(message: String, detail: String)
        case playbackRange(String)
        case analyzingWaveform
        case inputNote(message: String, detail: String)
        case debugSource(String)
    }

    private(set) var status: Status?
    /// Off in the Dual Deck window, which shows larger times: the status has the whole line.
    var showsTimes = true {
        didSet {
            timeLabel.isHidden = !showsTimes
            durationLabel.isHidden = !showsTimes
            needsLayout = true
        }
    }

    let timeLabel = DeckStatusLineView.label(color: .white.withAlphaComponent(0.35))
    let statusLabel = DeckStatusLineView.label(color: .white.withAlphaComponent(0.35))
    let durationLabel = DeckStatusLineView.label(color: .white.withAlphaComponent(0.35))
    private let spinner = NSProgressIndicator()

    init(player: PlayerViewModel, sync: SyncViewModel?) {
        self.player = player
        self.sync = sync
        super.init(frame: NSRect(x: 0, y: 0, width: 100, height: Self.height))
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.isHidden = true
        spinner.style = .spinning
        spinner.controlSize = .mini
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
        [timeLabel, statusLabel, durationLabel, spinner].forEach(addSubview)
        subscribe()
        reconcile()
        updateTime()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }

    private static func label(color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = font
        label.textColor = color
        label.maximumNumberOfLines = 1
        label.cell?.truncatesLastVisibleLine = true
        return label
    }

    private func subscribe() {
        let changed: (Any) -> Void = { [weak self] _ in self?.setNeedsReconcile() }
        sync?.$state.sink(receiveValue: changed).store(in: &subscriptions)
        #if DEBUG
        sync?.$inputNotice.sink(receiveValue: changed).store(in: &subscriptions)
        player.webSound.$waveformDebugSource.sink(receiveValue: changed).store(in: &subscriptions)
        #endif
        player.$playbackRange.sink(receiveValue: changed).store(in: &subscriptions)
        player.$durationSeconds.sink(receiveValue: changed).store(in: &subscriptions)
        player.$browserInputActive.sink(receiveValue: changed).store(in: &subscriptions)
        player.webSound.$isWaveformLoading.sink(receiveValue: changed).store(in: &subscriptions)
        player.playbackClock.changes.sink { [weak self] in self?.updateTime() }.store(in: &subscriptions)
    }

    /// `@Published` sends before the value is stored, so the line reads it on the next turn.
    private func setNeedsReconcile() {
        guard !needsReconcile else { return }
        needsReconcile = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsReconcile else { return }
            self.reconcile()
        }
    }

    private func currentStatus() -> Status? {
        #if DEBUG
        let notice = sync?.inputNotice
        #else
        let notice: MicInputNotice? = nil
        #endif
        if let error = sync?.errorMessage { return .syncError(error) }
        if let notice, notice.isWarning { return .inputWarning(message: notice.message, detail: notice.detail) }
        if let range = player.playbackRangeFormatted { return .playbackRange(range) }
        if player.browserInputActive && player.webSound.isWaveformLoading { return .analyzingWaveform }
        if let notice { return .inputNote(message: notice.message, detail: notice.detail) }
        #if DEBUG
        if player.browserInputActive, let source = player.webSound.waveformDebugSource { return .debugSource(source) }
        #endif
        return nil
    }

    func reconcile() {
        needsReconcile = false
        setText(player.durationFormatted, of: durationLabel)
        let next = currentStatus()
        guard next != status else { return }
        status = next
        var toolTip: String?
        switch next {
        case .syncError(let text):
            show(text, color: .systemRed.withAlphaComponent(0.9))
        case .inputWarning(let message, let detail):
            show(message, color: .systemOrange.withAlphaComponent(0.9))
            toolTip = detail
        case .playbackRange(let text):
            show(text, color: .white.withAlphaComponent(0.6))
            toolTip = "Playback range. Right-click to play the whole file again."
        case .analyzingWaveform:
            show("Analyzing waveform...", color: .white.withAlphaComponent(0.5))
        case .inputNote(let message, let detail):
            show(message, color: .white.withAlphaComponent(0.6))
            toolTip = detail
        case .debugSource(let text):
            show(text, color: .systemCyan.withAlphaComponent(0.65))
        case nil:
            statusLabel.stringValue = ""
        }
        statusLabel.isHidden = next == nil
        statusLabel.toolTip = toolTip
        // Only the range text has a menu.
        if case .playbackRange = next {
            statusLabel.menu = playbackRangeMenu
        } else {
            statusLabel.menu = nil
        }
        if next == .analyzingWaveform {
            spinner.isHidden = false
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
        }
        needsLayout = true
    }

    private func show(_ text: String, color: NSColor) {
        statusLabel.stringValue = text
        statusLabel.textColor = color
    }

    private func setText(_ text: String, of label: NSTextField) {
        guard label.stringValue != text else { return }
        label.stringValue = text
        needsLayout = true
    }

    func updateTime() {
        setText(TimeFormatter.format(seconds: player.playbackClock.seconds), of: timeLabel)
    }

    // MARK: Layout

    /// Places a label so its text, not its frame, spans `rect`.
    private func place(_ label: NSTextField, textRect rect: NSRect) {
        // Pixel-aligned like SwiftUI, which places text on half points on a Retina screen;
        // the width only grows, so the text never truncates.
        let frame = label.frame(forAlignmentRect: rect)
        let scale = window?.backingScaleFactor ?? 2
        label.frame = NSRect(x: (frame.minX * scale).rounded() / scale, y: (frame.minY * scale).rounded() / scale,
                             width: (frame.width * scale).rounded(.up) / scale,
                             height: (frame.height * scale).rounded(.up) / scale)
    }

    private func textWidth(_ label: NSTextField) -> CGFloat {
        label.alignmentRect(forFrame: NSRect(origin: .zero, size: label.fittingSize)).width
    }

    override func layout() {
        super.layout()
        let height = bounds.height
        let timeWidth = textWidth(timeLabel)
        let durationWidth = textWidth(durationLabel)
        place(timeLabel, textRect: NSRect(x: 0, y: 0, width: timeWidth, height: height))
        place(durationLabel, textRect: NSRect(x: bounds.width - durationWidth, y: 0, width: durationWidth, height: height))
        guard status != nil else { return }

        // Spacers on both sides keep the status in the middle of the gap.
        let gapStart = showsTimes ? timeWidth + Self.spacing * 2 : 0
        let gapEnd = showsTimes ? bounds.width - durationWidth - Self.spacing * 2 : bounds.width
        let spinnerWidth: CGFloat = status == .analyzingWaveform ? 10 + 4 : 0
        let available = max(0, gapEnd - gapStart)
        let contentWidth = min(available, textWidth(statusLabel) + spinnerWidth)
        let x = (gapStart + gapEnd - contentWidth) / 2
        if spinnerWidth > 0 {
            spinner.frame = NSRect(x: x, y: ((height - 10) / 2).rounded(), width: 10, height: 10)
        }
        place(statusLabel, textRect: NSRect(x: x + spinnerWidth, y: 0,
                                            width: max(0, contentWidth - spinnerWidth), height: height))
    }

    // MARK: Menu

    private lazy var playbackRangeMenu: NSMenu = {
        let menu = NSMenu()
        let item = NSMenuItem(title: "Clear Playback Range", action: #selector(clearPlaybackRange), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return menu
    }()

    @objc private func clearPlaybackRange() {
        player.clearPlaybackRange()
    }
}
