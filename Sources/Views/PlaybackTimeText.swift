import SwiftUI

/// The deck's elapsed time; the only text that changes as playback runs.
struct PlaybackTimeText: View {
    @ObservedObject var clock: PlaybackClock

    var body: some View {
        Text(TimeFormatter.format(seconds: clock.seconds))
    }
}
