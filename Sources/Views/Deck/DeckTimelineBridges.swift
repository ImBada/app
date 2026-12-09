import Combine
import SwiftUI

// Hosts the AppKit timeline views in the SwiftUI deck until the deck itself moves to AppKit.

/// The waveform a deck shows: the linked browser tab's while its input is active.
@MainActor
private func deckWaveform(player: PlayerViewModel, waveform: WaveformViewModel) -> AnyPublisher<WaveformData?, Never> {
    Publishers.CombineLatest3(player.$browserInputActive, player.$browserWaveformData, waveform.$waveformData)
        .map { browserActive, browserData, fileData in browserActive ? browserData : fileData }
        .eraseToAnyPublisher()
}

struct DeckOverviewBar: NSViewRepresentable {
    let player: PlayerViewModel
    let sync: SyncViewModel
    let waveform: WaveformViewModel

    func makeNSView(context: Context) -> DeckOverviewBarView {
        DeckOverviewBarView(player: player, sync: sync, waveform: deckWaveform(player: player, waveform: waveform))
    }

    func updateNSView(_ view: DeckOverviewBarView, context: Context) {}
}

struct DeckStatusLine: NSViewRepresentable {
    let player: PlayerViewModel
    let sync: SyncViewModel

    func makeNSView(context: Context) -> DeckStatusLineView {
        DeckStatusLineView(player: player, sync: sync)
    }

    func updateNSView(_ view: DeckStatusLineView, context: Context) {}
}

struct DeckWaveformStrip: NSViewRepresentable {
    let player: PlayerViewModel
    let midi: MIDIViewModel
    let waveform: WaveformViewModel

    func makeNSView(context: Context) -> DeckWaveformStripView {
        DeckWaveformStripView(player: player, midi: midi, waveform: deckWaveform(player: player, waveform: waveform))
    }

    func updateNSView(_ view: DeckWaveformStripView, context: Context) {}
}
