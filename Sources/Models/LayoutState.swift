import Foundation

/// How the app is set up, as a layout keeps it besides its windows and input mappings: loading the
/// layout replaces all of it. The rule for what belongs here is in CONTRIBUTING.md, "Layouts": a new
/// setting or saved state goes in here, or on the list there of what a layout leaves out.
///
/// Each part is read on its own. One that is missing (a layout from before it) or that this build
/// cannot read is nil, and loading the layout then leaves that part of the app as it is.
struct LayoutState: Codable {
    /// Master Output and the Layers window.
    struct Master: Codable {
        /// Nil is None.
        var deckA: Int?
        var deckB: Int?
        var crossfade: Float
        /// `MasterBlendMode`.
        var blendMode: Int32
        var fadeBeats: Int
        var opacity: Float
        var layers: MasterLayerStack
    }

    /// What the Effects window sets, by `FXScope.path`, also of decks that are closed.
    struct Effects: Codable {
        var chains: [String: FXChain]
        /// The preset each chain came from (`LayoutState.effectPresets`).
        var presets: [String: UUID]
        /// Whose sound each reacts to (`FXAudioSource.path`), where it is not Auto.
        var audio: [String: String]
    }

    struct CueLists: Codable {
        var lists: [CueList]
        var selected: UUID
        var isArmed: Bool
        var isLocked: Bool
    }

    /// One Clips window, under the number that `WindowLayout.clipsWindows` and the mappings know it by.
    struct Clips: Codable, Equatable {
        var id: Int
        var name: String
        /// As in its file, those this build cannot read too.
        var tabs: [JSONValue]
        var selected: UUID
        /// How many clips a Bank has in a row. Not in layouts from up to 2.1.0-b7.
        var perRow: Int?
        /// Into `ClipsModel.tileWidths`.
        var tileStep: Int
        var isSidebarVisible: Bool
        var sidebarWidth: Double
    }

    /// One profile of the Dashboard, under the number that `WindowLayout.dashboards` and the
    /// mappings know it by.
    struct Dashboard: Codable, Equatable {
        var id: Int
        var name: String
        var isOn: Bool
        /// As in the Dashboard's file, those this build cannot read too.
        var controls: [JSONValue]
    }

    struct Timecode: Codable, Equatable {
        /// `TimecodeSource` and `TimecodeRate`.
        var source: String
        var rate: Int
    }

    /// The BPM Clock and MIDI Clock.
    struct Clock: Codable, Equatable {
        /// "auto", "tap" or a deck, "deck1".
        var source: String
        /// Tap's.
        var bpm: Double?
        /// `BeatQuantizer.Mode`.
        var quantize: String
        /// Nil where there is no MIDI Clock.
        var sendsMIDIClock: Bool?
        var midiClockOffset: Double?
    }

    /// What is set on one open deck or mini deck, but not its video.
    struct Deck: Codable, Equatable {
        var volume: Float
        var isMuted: Bool
        var isLooping: Bool
        var rate: Float
        var isMediaLoadLocked: Bool
        /// Its own output; nil follows Settings.
        var audioOutput: AudioDeviceSelection?
    }

    // Constants without a value: one that is added but not saved in `WindowLayouts.currentState()` does not compile.
    let master: Master?
    let effects: Effects?
    /// The whole library of effect presets, each as in its file.
    let effectPresets: [JSONValue]?
    let cueLists: CueLists?
    /// Nil in a build without that window (`BetaFeature.clips`).
    let clips: [Clips]?
    let dashboards: [Dashboard]?
    let timecode: Timecode?
    let clock: Clock?
    /// By number, as in `WindowLayout`.
    let decks: [Int: Deck]?
    /// The numbers with Play on Load on, those of closed decks too.
    let decksPlayingOnLoad: [Int]?
    /// The numbers with Q on, those of closed decks too.
    let decksQuantized: [Int]?
    /// The seconds the decks' waveforms show.
    let waveformSeconds: Double?
    /// The Settings window's (`LayoutSetting`), by name.
    let settings: [String: JSONValue]?
}

extension LayoutState {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys) -> T? {
            guard container.contains(key) else { return nil }
            do { return try container.decode(T.self, forKey: key) } catch {
                print("[Layout] Could not read \(key.stringValue): \(error)")
                return nil
            }
        }
        self.init(
            master: read(.master),
            effects: read(.effects),
            effectPresets: read(.effectPresets),
            cueLists: read(.cueLists),
            clips: (read(.clips) as SavedClips?)?.all,
            dashboards: read(.dashboards),
            timecode: read(.timecode),
            clock: read(.clock),
            decks: read(.decks),
            decksPlayingOnLoad: read(.decksPlayingOnLoad),
            decksQuantized: read(.decksQuantized),
            waveformSeconds: read(.waveformSeconds),
            settings: read(.settings)
        )
    }
}

extension LayoutState.Clips {
    /// One from before there could be more has neither number nor name.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decodeIfPresent(Int.self, forKey: .id) ?? MIDIMappingStore.clipsDeck,
            name: try container.decodeIfPresent(String.self, forKey: .name) ?? ClipLibrary.firstName,
            tabs: try container.decode([JSONValue].self, forKey: .tabs),
            selected: try container.decode(UUID.self, forKey: .selected),
            perRow: try container.decodeIfPresent(Int.self, forKey: .perRow),
            tileStep: try container.decode(Int.self, forKey: .tileStep),
            isSidebarVisible: try container.decode(Bool.self, forKey: .isSidebarVisible),
            sidebarWidth: try container.decode(Double.self, forKey: .sidebarWidth)
        )
    }
}

/// A list, or the only one in layouts from before there could be more (up to 2.1.0-b5).
private struct SavedClips: Decodable {
    let all: [LayoutState.Clips]

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let one = try? container.decode(LayoutState.Clips.self) { all = [one] } else { all = try container.decode([LayoutState.Clips].self) }
    }
}

/// One setting of `AppSettings` that a layout keeps, under its name there.
@MainActor
struct LayoutSetting {
    let name: String
    private let read: (AppSettings) -> JSONValue?
    private let write: (JSONValue, AppSettings) -> Void

    private init<Value: Codable & Equatable>(_ name: String, _ path: ReferenceWritableKeyPath<AppSettings, Value>) {
        self.name = name
        read = { settings in
            try? JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(settings[keyPath: path]))
        }
        write = { stored, settings in
            // One that is the same is not set again: setting some restarts Syphon or the sound.
            guard let value = try? JSONDecoder().decode(Value.self, from: JSONEncoder().encode(stored)),
                  value != settings[keyPath: path] else { return }
            settings[keyPath: path] = value
        }
    }

    static let all = [
        LayoutSetting("isFXDisabled", \.isFXDisabled),
        LayoutSetting("syphonBaseName", \.syphonBaseName),
        LayoutSetting("latencyOffset", \.latencyOffset),
        LayoutSetting("displayTimingOffset", \.displayTimingOffset),
        LayoutSetting("automationOffset", \.automationOffset),
        LayoutSetting("selectedInputDevice", \.selectedInputDevice),
        LayoutSetting("selectedOutputDevice", \.selectedOutputDevice),
        LayoutSetting("normalizeAudio", \.normalizeAudio),
        LayoutSetting("waveformColorStyle", \.waveformColorStyle),
        LayoutSetting("smoothWaveform", \.smoothWaveform),
        LayoutSetting("waveformPlayheadPosition", \.waveformPlayheadPosition),
        LayoutSetting("masterTempo", \.masterTempo),
        LayoutSetting("slowRate", \.slowRate),
        LayoutSetting("fastRate", \.fastRate),
        LayoutSetting("playbackRateRangePercent", \.playbackRateRangePercent),
        LayoutSetting("miniDeckPlaybackRateRangePercent", \.miniDeckPlaybackRateRangePercent),
        LayoutSetting("markerMagnetic", \.markerMagnetic),
        LayoutSetting("outputBackground", \.outputBackground),
        LayoutSetting("masterResolution", \.masterResolution),
        LayoutSetting("masterFrameRate", \.masterFrameRate),
        LayoutSetting("oscEnabled", \.oscEnabled),
        LayoutSetting("oscPort", \.oscPort),
        LayoutSetting("oscAllowedSenders", \.oscAllowedSenders),
    ]

    /// Those a layout leaves out: what this Mac has room for, and the Web Browser's.
    static let leftOut: Set<String> = [
        "frameCacheMB", "timelinePreviewCacheMB", "webVideoCacheLimitGB",
        "webBrowserHomePage", "webBrowserHistoryEnabled", "webBrowserHistoryRetention",
    ]

    static func values(of settings: AppSettings) -> [String: JSONValue] {
        Dictionary(uniqueKeysWithValues: all.compactMap { setting in
            setting.read(settings).map { (setting.name, $0) }
        })
    }

    /// Those not in `values` stay as they are.
    static func apply(_ values: [String: JSONValue], to settings: AppSettings) {
        for setting in all {
            if let value = values[setting.name] { setting.write(value, settings) }
        }
    }
}
