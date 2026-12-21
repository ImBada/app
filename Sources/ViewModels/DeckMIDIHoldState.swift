import Combine
import Foundation

@MainActor
final class DeckMIDIHoldState: ObservableObject {
    private static let jogIdleNanoseconds: UInt64 = 140_000_000
    private static let platterPriorityNanoseconds: UInt64 = 50_000_000
    private var activeNudges = Set<MIDIAction>()
    private var jogFinishTask: Task<Void, Never>?
    private var jogScratchPosition: Double?
    private var jogBaseRate: Float?
    private var isJogPitchBending = false
    private var lastJogEventNanoseconds: UInt64?
    private var lastPlatterEventNanoseconds: UInt64?
    private var smoothedJogVelocity: Float = 0

    func pressNudge(_ action: MIDIAction, on player: PlayerViewModel) {
        activeNudges.insert(action)
        guard !isJogPitchBending, jogScratchPosition == nil else { return }
        applyHeldNudge(on: player)
    }

    func releaseNudge(_ action: MIDIAction, on player: PlayerViewModel) {
        activeNudges.remove(action)
        guard !isJogPitchBending, jogScratchPosition == nil else { return }
        applyHeldNudge(on: player)
    }

    func applyJogWheel(
        action: MIDIAction,
        delta: Int,
        mode: MIDIRelativeMode,
        on player: PlayerViewModel
    ) {
        guard action.isRelative, delta != 0, player.hasPlayableTimeline else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if mode == .centeredVelocity {
            if action == .jogWheel {
                lastPlatterEventNanoseconds = now
            } else if action == .jogRing,
                      let platterEvent = lastPlatterEventNanoseconds,
                      now >= platterEvent,
                      now - platterEvent <= Self.platterPriorityNanoseconds {
                return
            }
        }
        let maximumDelta = mode == .centeredVelocity ? 63 : 32
        let boundedDelta = max(-maximumDelta, min(maximumDelta, delta))
        let eventInterval: Double
        if let previous = lastJogEventNanoseconds, now > previous {
            eventInterval = min(0.1, max(1.0 / 500.0, Double(now - previous) / 1_000_000_000))
        } else {
            eventInterval = 1.0 / 60.0
        }

        let shouldScratch = player.playbackState != .playing
            || action.scratchesDuringPlayback
        if !shouldScratch {
            if jogScratchPosition != nil {
                player.endScratch()
                jogScratchPosition = nil
            }
            if !isJogPitchBending {
                jogBaseRate = player.currentRate
                smoothedJogVelocity = 0
            }
            isJogPitchBending = true

            let bend: Float
            if mode == .centeredVelocity {
                bend = Float(action.centeredJogSpeed(for: boundedDelta) / 4.0) * 0.35
            } else {
                let instantaneousVelocity = Float(boundedDelta) / Float(eventInterval)
                if smoothedJogVelocity.sign != instantaneousVelocity.sign {
                    smoothedJogVelocity = instantaneousVelocity
                } else {
                    smoothedJogVelocity = smoothedJogVelocity * 0.55
                        + instantaneousVelocity * 0.45
                }
                bend = max(-0.35, min(0.35, smoothedJogVelocity * 0.0006))
            }
            let baseRate = jogBaseRate ?? player.currentRate
            player.setJogNudgeRate(max(0.1, min(2.0, baseRate * (1 + bend))))
        } else {
            if isJogPitchBending {
                isJogPitchBending = false
                jogBaseRate = nil
                player.setJogNudgeRate(nil)
            }
            guard player.durationSeconds > 0 else { return }
            let displacementSeconds: Double
            if mode == .centeredVelocity {
                displacementSeconds = action.centeredJogSpeed(for: boundedDelta) * eventInterval
            } else {
                displacementSeconds = Double(boundedDelta) / 60.0
            }
            if jogScratchPosition == nil {
                if !activeNudges.isEmpty {
                    player.setJogNudgeRate(nil)
                }
                // Move on from where the engine holds the scratch, which is
                // where the waveform shows it, not the clock's last tick.
                jogScratchPosition = player.startScratch(initialDisplacementSeconds: displacementSeconds)
                    ?? player.normalizedPosition
            }
            guard let position = jogScratchPosition else { return }
            // Clamp the accumulated position too, so turning back moves at once.
            let next = player.clampedToPlaybackRange(
                position + displacementSeconds / player.durationSeconds
            )
            jogScratchPosition = next
            player.scratchSeek(toNormalized: next)
        }

        lastJogEventNanoseconds = now
        scheduleJogFinish(on: player)
    }

    func cancel(on player: PlayerViewModel) {
        jogFinishTask?.cancel()
        jogFinishTask = nil
        activeNudges.removeAll()
        finishJogWheel(on: player)
        player.setJogNudgeRate(nil)
    }

    private func finishJogWheel(on player: PlayerViewModel) {
        jogFinishTask?.cancel()
        jogFinishTask = nil
        let didFinishScratch = jogScratchPosition != nil
        if didFinishScratch {
            player.endScratch()
            jogScratchPosition = nil
        }
        if isJogPitchBending {
            isJogPitchBending = false
            jogBaseRate = nil
            applyHeldNudge(on: player)
        } else if didFinishScratch {
            applyHeldNudge(on: player)
        }
        lastJogEventNanoseconds = nil
        lastPlatterEventNanoseconds = nil
        smoothedJogVelocity = 0
    }

    private func scheduleJogFinish(on player: PlayerViewModel) {
        guard jogFinishTask == nil else { return }
        jogFinishTask = Task { [weak self, weak player] in
            while !Task.isCancelled {
                guard let self, let player,
                      let lastEvent = self.lastJogEventNanoseconds else { return }
                let now = DispatchTime.now().uptimeNanoseconds
                let elapsed = now > lastEvent ? now - lastEvent : 0
                if elapsed >= Self.jogIdleNanoseconds {
                    self.finishJogWheel(on: player)
                    return
                }
                let remaining = Self.jogIdleNanoseconds - elapsed
                try? await Task.sleep(for: .nanoseconds(Int64(remaining)))
            }
        }
    }

    private func applyHeldNudge(on player: PlayerViewModel) {
        if activeNudges.contains(.nudgeFast) {
            player.setJogNudgeRate(AppSettings.shared.fastRate)
        } else if activeNudges.contains(.nudgeSlow) {
            player.setJogNudgeRate(AppSettings.shared.slowRate)
        } else {
            player.setJogNudgeRate(nil)
        }
    }
}
