import Foundation

/// A speed or an interval set in beats of the BPM Clock instead of its own unit (#242), for the
/// values a shape (`FXAutomation`) cannot move. Not only the length follows the tempo: the
/// effect's cycles start on the beat, so a Strobe at one beat flashes at the start of each.
///
/// Off keeps the period, and the value set by hand or a mapping comes back.
struct FXBeatSnap: Equatable, Sendable {
    var isOn: Bool
    /// The length of a cycle or an interval, in beats.
    var every: Double {
        didSet { every = FXAutomation.clampedEvery(every) }
    }

    init(every: Double, isOn: Bool = true) {
        self.isOn = isOn
        self.every = FXAutomation.clampedEvery(every)
    }

    /// "½ beat", "2 beats" or "1 bar", shown in place of the value.
    var title: String {
        switch every {
        case 1: return "1 beat"
        case ..<1: return "\(FXAutomation.everyTitle(every)) beat"
        case _ where every.truncatingRemainder(dividingBy: 4) == 0:
            return every == 4 ? "1 bar" : "\(Int(every / 4)) bars"
        default: return "\(FXAutomation.everyTitle(every)) beats"
        }
    }
}

extension FXBeatSnap: Codable {
    private enum CodingKeys: String, CodingKey, CaseIterable { case on, every }

    /// The period is required. A record with anything else in it, such as a shape, which has a
    /// period too, is a later build's and fails, so it is kept as read.
    init(from decoder: Decoder) throws {
        let known = Set(CodingKeys.allCases.map(\.rawValue))
        guard try Set([String: JSONValue](from: decoder).keys).isSubset(of: known) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown field"))
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let every = try container.decode(Double.self, forKey: .every)
        guard every.isFinite, every > 0 else {
            throw DecodingError.dataCorruptedError(forKey: .every, in: container, debugDescription: "Bad period")
        }
        self.init(every: every, isOn: try container.decodeIfPresent(Bool.self, forKey: .on) ?? true)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isOn, forKey: .on)
        try container.encode(every, forKey: .every)
    }
}

/// Marks a parameter that can be set in beats (`FXParameter.beats`) and how. At most one per
/// effect.
struct FXBeatChoices: Sendable {
    enum Use: Sendable {
        /// Cycles a second, all the shader reads its time through (`fxPhase`, `fxTick`). In beats,
        /// that time counts cycles from the clock's first beat and the rate is 1, or −1 for a
        /// value set below 0 (`FXChain.Step.cycleBeats`).
        case rate
        /// Seconds between stored frames (`FXFrameHistory.interval`). In beats, a frame is stored
        /// as each period starts (`FXChain.Step.Frames.beats`).
        case frameInterval
    }

    let use: Use
    /// The periods the popover offers, in beats.
    let periods: [Double]
    /// The one it starts with.
    var initial: Double = 1

    /// A flash or a new pattern every quarter beat to every bar.
    static let rate = FXBeatChoices(use: .rate, periods: [0.25, 0.5, 1, 2, 4])

    /// The index of the period offered that is nearest to `every`.
    func index(nearest every: Double) -> Int {
        periods.indices.min { abs(log2(periods[$0] / every)) < abs(log2(periods[$1] / every)) } ?? 0
    }
}

extension FXDefinition {
    /// How the control is set in beats, nil for one that is not a time.
    func beatChoices(_ control: FXControl) -> FXBeatChoices? {
        guard case .parameter(let id) = control else { return nil }
        return parameters.first { $0.id == id }?.beats
    }
}

extension FXInstance {
    /// The control's period while it is set in beats, nil while its own value counts.
    func activeSnap(for control: FXControl) -> FXBeatSnap? {
        snaps[control].flatMap { $0.isOn ? $0 : nil }
    }
}
