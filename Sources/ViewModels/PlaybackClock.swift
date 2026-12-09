import Combine

/// The deck's playback time, for the few views that move with it (the
/// overview playhead and the time label). Kept out of `PlayerViewModel` so
/// time passing during playback does not redraw the rest of the deck.
@MainActor
final class PlaybackClock {
    private(set) var seconds: Double = 0
    /// Sent after the time changed in a way views show; read `seconds` right away.
    let changes = PassthroughSubject<Void, Never>()
    private var shownText = ""
    private var tickCount = 0

    /// Time moved by playback. Views hear about it when the shown second
    /// changes and on every fourth tick, which moves the overview playhead
    /// about 15 times a second on the 60 Hz UI timer. A paused deck stays quiet.
    func advance(to seconds: Double) {
        guard seconds != self.seconds else { return }
        tickCount &+= 1
        let text = TimeFormatter.format(seconds: seconds)
        guard text != shownText || tickCount % 4 == 0 else {
            self.seconds = seconds
            return
        }
        self.seconds = seconds
        shownText = text
        changes.send()
    }

    /// A jump (seek, load, unload) that observers should show at once.
    func jump(to seconds: Double) {
        self.seconds = seconds
        shownText = TimeFormatter.format(seconds: seconds)
        changes.send()
    }

    func normalizedPosition(duration: Double) -> Double {
        guard duration > 0 else { return 0 }
        return seconds / duration
    }
}
