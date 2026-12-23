import Combine
import CoreAudio
import XCTest

/// Audio device selections are stored by Core Audio UID (vjdeck/app#11):
/// AudioDeviceIDs change across reboots and Bluetooth reconnects, so a saved
/// number could later point at another device.
final class AudioDeviceSelectionTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = InMemoryDefaults()
    }

    override func tearDown() {
        defaults = nil
        super.tearDown()
    }

    private var store: AudioDeviceSettingsStore {
        AudioDeviceSettingsStore(defaults: defaults)
    }

    private static func device(
        _ id: AudioDeviceID,
        _ uid: String,
        _ name: String,
        inputs: Int = 0,
        outputs: Int = 0
    ) -> AudioDeviceInfo {
        AudioDeviceInfo(id: id, uid: uid, name: name, inputChannelCount: inputs, outputChannelCount: outputs)
    }

    // MARK: - Selection

    func testSelectionsCompareByUIDOnly() {
        let original = AudioDeviceSelection.device(uid: "usb", name: "USB Audio")
        let renamed = AudioDeviceSelection.device(uid: "usb", name: "Studio Interface")

        XCTAssertEqual(original, renamed)
        XCTAssertEqual(Set([original, renamed]).count, 1)
        XCTAssertNotEqual(original, .device(uid: "other", name: "USB Audio"))
        XCTAssertNotEqual(original, .systemDefault)
        XCTAssertEqual(AudioDeviceSelection.systemDefault, .systemDefault)
    }

    func testSelectionPersistenceRoundTripKeepsUIDAndName() {
        let selection = AudioDeviceSelection.device(uid: "AppleUSBAudioEngine:1", name: "USB Audio")

        store.save(selection, forKey: AudioDeviceSettingsStore.outputKey)
        let loaded = store.selection(forKey: AudioDeviceSettingsStore.outputKey)

        XCTAssertEqual(loaded.uid, "AppleUSBAudioEngine:1")
        XCTAssertEqual(loaded.name, "USB Audio")

        store.save(.systemDefault, forKey: AudioDeviceSettingsStore.outputKey)
        XCTAssertNil(defaults.object(forKey: AudioDeviceSettingsStore.outputKey))
        XCTAssertEqual(store.selection(forKey: AudioDeviceSettingsStore.outputKey), .systemDefault)
    }

    func testMissingOrUnreadableSelectionIsSystemDefault() {
        XCTAssertEqual(store.selection(forKey: AudioDeviceSettingsStore.inputKey), .systemDefault)

        let unreadable: [Any] = [
            Data("not json".utf8),
            Data(#"{}"#.utf8),
            Data(#"{"aggregate":{"uids":["a","b"]}}"#.utf8),
            Data(#"{"device":{"uid":"usb"}}"#.utf8),
            Data(#"{"device":"usb"}"#.utf8),
            #"{"device":{"name":"USB Audio","uid":"usb"}}"#,
            146
        ]
        for value in unreadable {
            defaults.set(value, forKey: AudioDeviceSettingsStore.inputKey)
            XCTAssertEqual(
                store.selection(forKey: AudioDeviceSettingsStore.inputKey),
                .systemDefault,
                "\(value)"
            )
        }
    }

    // MARK: - Stored format

    /// What this version writes. Changing it would reset everyone's saved
    /// devices, so the decoder must keep reading exactly this.
    func testStoredFormatFixturesDecode() {
        let fixtures: [(String, AudioDeviceSelection, String?)] = [
            (#"{"device":{"name":"USB Audio","uid":"AppleUSBAudioEngine:1"}}"#,
             .device(uid: "AppleUSBAudioEngine:1", name: "USB Audio"), "USB Audio"),
            (#"{"device":{"uid":"AppleUSBAudioEngine:1","name":"USB Audio"}}"#,
             .device(uid: "AppleUSBAudioEngine:1", name: "USB Audio"), "USB Audio"),
            // Keys a later version might add are ignored.
            (#"{"device":{"name":"USB Audio","uid":"AppleUSBAudioEngine:1","transport":"usb"}}"#,
             .device(uid: "AppleUSBAudioEngine:1", name: "USB Audio"), "USB Audio"),
            (#"{"device":{"name":"USB Audio","uid":"AppleUSBAudioEngine:1"},"savedBy":"1.10"}"#,
             .device(uid: "AppleUSBAudioEngine:1", name: "USB Audio"), "USB Audio"),
            (#"{"systemDefault":{}}"#, .systemDefault, nil)
        ]
        for (json, expected, name) in fixtures {
            defaults.set(Data(json.utf8), forKey: AudioDeviceSettingsStore.outputKey)
            let loaded = store.selection(forKey: AudioDeviceSettingsStore.outputKey)
            XCTAssertEqual(loaded, expected, json)
            XCTAssertEqual(loaded.name, name, json)
        }
    }

    func testStoredFormatEncodesUnchanged() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(
            String(decoding: try encoder.encode(AudioDeviceSelection.device(uid: "AppleUSBAudioEngine:1", name: "USB Audio")), as: UTF8.self),
            #"{"device":{"name":"USB Audio","uid":"AppleUSBAudioEngine:1"}}"#
        )
        XCTAssertEqual(
            String(decoding: try encoder.encode(AudioDeviceSelection.systemDefault), as: UTF8.self),
            #"{"systemDefault":{}}"#
        )

        store.save(.device(uid: "usb", name: "USB Audio"), forKey: AudioDeviceSettingsStore.inputKey)
        let saved = try XCTUnwrap(defaults.data(forKey: AudioDeviceSettingsStore.inputKey))
        let object = try JSONSerialization.jsonObject(with: saved) as? NSDictionary
        XCTAssertEqual(object, ["device": ["uid": "usb", "name": "USB Audio"]] as NSDictionary)
    }

    // MARK: - Renamed devices

    func testRenamedSelectionTakesTheListedName() {
        let saved = AudioDeviceSelection.device(uid: "airpods", name: "AirPods")
        let devices = [
            Self.device(10, "speakers", "MacBook Speakers", outputs: 2),
            Self.device(20, "airpods", "Bada's AirPods", inputs: 1, outputs: 2)
        ]

        let renamed = saved.renamed(in: devices)
        XCTAssertEqual(renamed?.uid, "airpods")
        XCTAssertEqual(renamed?.name, "Bada's AirPods")
        XCTAssertEqual(renamed.map { $0.isRename(of: saved) }, true)

        XCTAssertNil(renamed?.renamed(in: devices), "already current")
        XCTAssertNil(saved.renamed(in: [devices[0]]), "not connected: keeps the saved name")
        XCTAssertNil(AudioDeviceSelection.systemDefault.renamed(in: devices))
        var unnamed = Self.device(20, "airpods", "Unknown Device", inputs: 1, outputs: 2)
        unnamed.isNameKnown = false
        XCTAssertNil(saved.renamed(in: [unnamed]), "a placeholder name is never saved")
        XCTAssertFalse(saved.isRename(of: saved))
        XCTAssertFalse(saved.isRename(of: .device(uid: "speakers", name: "AirPods")))
        XCTAssertFalse(AudioDeviceSelection.systemDefault.isRename(of: .systemDefault))
    }

    // MARK: - Migration from numeric IDs

    func testMigrationDropsSavedInputID() {
        defaults.set(159, forKey: AudioDeviceSettingsStore.legacyInputKey)
        var lookups: [AudioDeviceID] = []

        store.migrateLegacyDeviceIDs { id in
            lookups.append(id)
            return Self.device(id, "airpods", "AirPods", inputs: 1, outputs: 2)
        }

        XCTAssertEqual(lookups, [], "a saved input ID may already point at another device; it is never looked up")
        XCTAssertEqual(store.selection(forKey: AudioDeviceSettingsStore.inputKey), .systemDefault)
        XCTAssertNil(defaults.object(forKey: AudioDeviceSettingsStore.inputKey))
        XCTAssertNil(defaults.object(forKey: AudioDeviceSettingsStore.legacyInputKey))
    }

    func testMigrationMovesSavedOutputIDToTheConnectedDevicesUID() {
        defaults.set(146, forKey: AudioDeviceSettingsStore.legacyOutputKey)
        var lookups: [AudioDeviceID] = []

        store.migrateLegacyDeviceIDs { id in
            lookups.append(id)
            return id == 146 ? Self.device(146, "usb-uid", "USB Audio", outputs: 2) : nil
        }

        XCTAssertEqual(lookups, [146])
        let migrated = store.selection(forKey: AudioDeviceSettingsStore.outputKey)
        XCTAssertEqual(migrated.uid, "usb-uid")
        XCTAssertEqual(migrated.name, "USB Audio")
        XCTAssertNil(defaults.object(forKey: AudioDeviceSettingsStore.legacyOutputKey))
    }

    func testMigrationResetsSavedOutputIDWithoutAConnectedOutputDevice() {
        // No device has the ID.
        defaults.set(146, forKey: AudioDeviceSettingsStore.legacyOutputKey)
        store.migrateLegacyDeviceIDs { _ in nil }
        XCTAssertEqual(store.selection(forKey: AudioDeviceSettingsStore.outputKey), .systemDefault)
        XCTAssertNil(defaults.object(forKey: AudioDeviceSettingsStore.legacyOutputKey))

        // The ID now belongs to an input-only device.
        defaults.set(146, forKey: AudioDeviceSettingsStore.legacyOutputKey)
        store.migrateLegacyDeviceIDs { Self.device($0, "mic-uid", "USB Mic", inputs: 1) }
        XCTAssertEqual(store.selection(forKey: AudioDeviceSettingsStore.outputKey), .systemDefault)
        XCTAssertNil(defaults.object(forKey: AudioDeviceSettingsStore.legacyOutputKey))
    }

    func testMigrationResetsLegacyOutputIDsThatCannotBeDevices() {
        for legacyID in [0, -5, Int(UInt32.max) + 1] {
            defaults.set(legacyID, forKey: AudioDeviceSettingsStore.legacyOutputKey)
            var lookups: [AudioDeviceID] = []

            let loaded = store.loadSelections { id in
                lookups.append(id)
                return Self.device(id, "usb-uid", "USB Audio", outputs: 2)
            }

            XCTAssertEqual(lookups, [], "\(legacyID)")
            XCTAssertEqual(loaded.output, .systemDefault, "\(legacyID)")
            XCTAssertNil(defaults.object(forKey: AudioDeviceSettingsStore.outputKey), "\(legacyID)")
            XCTAssertNil(defaults.object(forKey: AudioDeviceSettingsStore.legacyOutputKey), "\(legacyID)")
        }
    }

    /// A legacy key next to a new one means an older version ran after this
    /// one and saved the user's latest choice there.
    func testLegacyKeysWinOverNewerSavedSelections() {
        store.save(.device(uid: "usb-mic", name: "USB Mic"), forKey: AudioDeviceSettingsStore.inputKey)
        store.save(.device(uid: "speakers", name: "Speakers"), forKey: AudioDeviceSettingsStore.outputKey)
        defaults.set(159, forKey: AudioDeviceSettingsStore.legacyInputKey)
        defaults.set(146, forKey: AudioDeviceSettingsStore.legacyOutputKey)

        let loaded = store.loadSelections { id in
            id == 146 ? Self.device(146, "usb-uid", "USB Audio", outputs: 2) : nil
        }

        XCTAssertEqual(loaded.input, .systemDefault)
        XCTAssertNil(defaults.object(forKey: AudioDeviceSettingsStore.inputKey))
        XCTAssertEqual(loaded.output, .device(uid: "usb-uid", name: "USB Audio"))

        // The legacy output ID no longer names a device: the system default,
        // not the newer saved selection.
        store.save(.device(uid: "speakers", name: "Speakers"), forKey: AudioDeviceSettingsStore.outputKey)
        defaults.set(146, forKey: AudioDeviceSettingsStore.legacyOutputKey)
        XCTAssertEqual(store.loadSelections { _ in nil }.output, .systemDefault)
        XCTAssertNil(defaults.object(forKey: AudioDeviceSettingsStore.outputKey))
    }

    /// What AppSettings starts with: legacy IDs are converted before the new
    /// keys are read, against the visible devices only.
    func testLoadSelectionsMigratesAgainstListedDevicesThenLoads() {
        let query = FakeAudioDeviceQuery([
            .init(id: 10, uid: "speakers", name: "MacBook Speakers", outputChannels: 2),
            // Answers ID and UID queries but is not in the device list, like
            // the hidden devices behind loopback and remote-desktop drivers.
            .init(id: 50, uid: "hidden-mirror", name: "Mirror", outputChannels: 2, isHidden: true)
        ])
        let directory = AudioDeviceDirectory(query: query)
        let savedInput = AudioDeviceSelection.device(uid: "usb-mic", name: "USB Mic")
        store.save(savedInput, forKey: AudioDeviceSettingsStore.inputKey)

        defaults.set(50, forKey: AudioDeviceSettingsStore.legacyOutputKey)
        var loaded = store.loadSelections(migratingWith: directory.device(withID:))
        XCTAssertEqual(loaded.output, .systemDefault, "a hidden device is never migrated to")
        XCTAssertEqual(loaded.input, savedInput)
        XCTAssertNil(defaults.object(forKey: AudioDeviceSettingsStore.legacyOutputKey))

        defaults.set(10, forKey: AudioDeviceSettingsStore.legacyOutputKey)
        loaded = store.loadSelections(migratingWith: directory.device(withID:))
        XCTAssertEqual(loaded.output, .device(uid: "speakers", name: "MacBook Speakers"))
        XCTAssertEqual(loaded.output.name, "MacBook Speakers")
        XCTAssertEqual(store.selection(forKey: AudioDeviceSettingsStore.outputKey), loaded.output)
    }

    func testMigrationRunsOnce() {
        defaults.set(159, forKey: AudioDeviceSettingsStore.legacyInputKey)
        defaults.set(146, forKey: AudioDeviceSettingsStore.legacyOutputKey)
        store.migrateLegacyDeviceIDs { Self.device($0, "usb-uid", "USB Audio", outputs: 2) }

        // Later choices survive the next launch's migration call, which
        // finds no legacy keys and queries nothing.
        let laterInput = AudioDeviceSelection.device(uid: "usb-mic", name: "USB Mic")
        let laterOutput = AudioDeviceSelection.device(uid: "speakers", name: "Speakers")
        store.save(laterInput, forKey: AudioDeviceSettingsStore.inputKey)
        store.save(laterOutput, forKey: AudioDeviceSettingsStore.outputKey)
        var lookups = 0
        store.migrateLegacyDeviceIDs { _ in
            lookups += 1
            return nil
        }

        XCTAssertEqual(lookups, 0)
        XCTAssertEqual(store.selection(forKey: AudioDeviceSettingsStore.inputKey), laterInput)
        XCTAssertEqual(store.selection(forKey: AudioDeviceSettingsStore.outputKey), laterOutput)
    }

    // MARK: - Directory

    func testDirectoryListsDevicesWithChannelsAndAUID() {
        let query = FakeAudioDeviceQuery([
            .init(id: 10, uid: "built-in-out", name: "MacBook Speakers", outputChannels: 2),
            .init(id: 11, uid: "built-in-in", name: "MacBook Microphone", inputChannels: 1),
            .init(id: 12, uid: "headset", name: "Headset", inputChannels: 1, outputChannels: 2),
            .init(id: 13, uid: "", name: "No UID", outputChannels: 2),
            .init(id: 14, uid: "no-streams", name: "No Streams")
        ], defaultOutputDeviceID: 12)
        let snapshot = AudioDeviceDirectory(query: query).snapshot()

        XCTAssertEqual(snapshot.devices.map(\.id), [10, 11, 12])
        XCTAssertEqual(snapshot.inputDevices.map(\.uid), ["built-in-in", "headset"])
        XCTAssertEqual(snapshot.outputDevices.map(\.uid), ["built-in-out", "headset"])
        XCTAssertEqual(snapshot.device(uid: "headset")?.inputChannelCount, 1)
        XCTAssertEqual(snapshot.device(uid: "headset")?.outputChannelCount, 2)
        XCTAssertEqual(snapshot.defaultOutputDeviceID, 12)
    }

    func testDirectoryResolvesUIDsToCurrentIDs() {
        let query = FakeAudioDeviceQuery([.init(id: 12, uid: "headset", name: "Headset", inputChannels: 1)])
        let directory = AudioDeviceDirectory(query: query)
        let headset = AudioDeviceSelection.device(uid: "headset", name: "Headset")

        XCTAssertEqual(directory.resolve(.systemDefault), .systemDefault)
        XCTAssertEqual(directory.resolve(headset), .device(12))

        query.remove(uid: "headset")
        XCTAssertEqual(directory.resolve(headset), .notConnected)

        query.add(.init(id: 40, uid: "headset", name: "Headset", inputChannels: 1))
        XCTAssertEqual(directory.resolve(headset), .device(40))
        XCTAssertEqual(directory.device(withID: 40)?.uid, "headset")
        XCTAssertNil(directory.device(withID: 12))
    }

    func testDirectoryIgnoresHiddenDevices() {
        let query = FakeAudioDeviceQuery([
            .init(id: 10, uid: "speakers", name: "MacBook Speakers", outputChannels: 2),
            .init(id: 50, uid: "hidden-mirror", name: "Mirror", outputChannels: 2, isHidden: true)
        ])
        let directory = AudioDeviceDirectory(query: query)

        XCTAssertEqual(query.uid(of: 50), "hidden-mirror", "the fake answers for it, as Core Audio does")
        XCTAssertEqual(directory.devices().map(\.id), [10])
        XCTAssertNil(directory.device(withID: 50))
        XCTAssertEqual(directory.device(withID: 10)?.uid, "speakers")
    }

    func testDirectoryReadsTransportTypes() {
        let query = FakeAudioDeviceQuery([
            .init(id: 10, uid: "built-in", name: "MacBook Microphone", inputChannels: 1,
                  transportType: kAudioDeviceTransportTypeBuiltIn),
            .init(id: 20, uid: "50-1B-6A-3B-4D-71:input", name: "JBL Tour Pro 3", inputChannels: 1,
                  transportType: kAudioDeviceTransportTypeBluetooth),
            .init(id: 30, uid: "le-headset", name: "LE Headset", inputChannels: 1,
                  transportType: kAudioDeviceTransportTypeBluetoothLE),
            .init(id: 40, uid: "unreadable", name: "Unreadable", inputChannels: 1)
        ])
        let devices = AudioDeviceDirectory(query: query).devices()

        XCTAssertEqual(devices.map(\.transportType), [
            kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeBluetooth,
            kAudioDeviceTransportTypeBluetoothLE, nil
        ])
        XCTAssertEqual(devices.map(\.isBluetooth), [false, true, true, false])
    }

    func testDirectoryMarksAMissingNameAsUnknown() {
        let query = FakeAudioDeviceQuery([
            .init(id: 10, uid: "speakers", name: "MacBook Speakers", outputChannels: 2),
            .init(id: 20, uid: "airpods", name: "", inputChannels: 1, outputChannels: 2)
        ])
        let devices = AudioDeviceDirectory(query: query).devices()

        XCTAssertEqual(devices.map(\.name), ["MacBook Speakers", "Unknown Device"])
        XCTAssertEqual(devices.map(\.isNameKnown), [true, false])
        XCTAssertNil(
            AudioDeviceSelection.device(uid: "airpods", name: "AirPods").renamed(in: devices),
            "the saved name is kept while Core Audio gives none"
        )
    }

    // MARK: - Picker rows

    func testPickerKeepsASavedDeviceThatIsNotConnected() {
        let devices = [Self.device(10, "speakers", "MacBook Speakers", outputs: 2)]
        let saved = AudioDeviceSelection.device(uid: "airpods", name: "AirPods")

        let options = AudioDevicePickerOption.options(devices: devices, keeping: saved)

        XCTAssertEqual(options.map(\.title), ["System Default", "MacBook Speakers", "AirPods (Not Connected)"])
        XCTAssertEqual(options.last?.selection, saved, "the saved device stays selected")
    }

    func testPickerShowsAConnectedDeviceUnderItsCurrentName() {
        let devices = [
            Self.device(10, "speakers", "MacBook Speakers", outputs: 2),
            Self.device(20, "airpods", "Bada's AirPods", outputs: 2)
        ]
        let saved = AudioDeviceSelection.device(uid: "airpods", name: "AirPods")

        let options = AudioDevicePickerOption.options(devices: devices, keeping: saved)

        XCTAssertEqual(options.map(\.title), ["System Default", "MacBook Speakers", "Bada's AirPods"])
        XCTAssertEqual(options.filter { $0.selection == saved }.count, 1)
    }

    func testPickerShowsTheSavedNameBeforeTheDeviceListLoads() {
        let saved = AudioDeviceSelection.device(uid: "airpods", name: "AirPods")

        XCTAssertEqual(
            AudioDevicePickerOption.options(devices: nil, keeping: saved).map(\.title),
            ["System Default", "AirPods"]
        )
        XCTAssertEqual(
            AudioDevicePickerOption.options(devices: nil, keeping: .systemDefault).map(\.title),
            ["System Default"]
        )
        XCTAssertEqual(AudioDevicePickerOption.deviceOptions(devices: [], keeping: .systemDefault), [])
    }

    /// Listening with a Bluetooth headset's microphone switches the headset
    /// to its call profile (vjdeck/app#16), so the microphone picker says so.
    func testMicrophonePickerMarksBluetoothInputs() {
        var headset = Self.device(20, "50-1B-6A-3B-4D-71:input", "JBL Tour Pro 3", inputs: 1)
        headset.transportType = kAudioDeviceTransportTypeBluetooth
        var hearingAid = Self.device(30, "le-headset", "LE Headset", inputs: 1)
        hearingAid.transportType = kAudioDeviceTransportTypeBluetoothLE
        var builtIn = Self.device(10, "built-in", "MacBook Microphone", inputs: 1)
        builtIn.transportType = kAudioDeviceTransportTypeBuiltIn
        let devices = [builtIn, headset, hearingAid]

        let options = AudioDevicePickerOption.options(devices: devices, keeping: headset.selection, marksBluetooth: true)

        XCTAssertEqual(options.map(\.title), [
            "System Default",
            "MacBook Microphone",
            "JBL Tour Pro 3 (Bluetooth: lowers headset audio quality)",
            "LE Headset (Bluetooth: lowers headset audio quality)"
        ])
        XCTAssertEqual(options.map(\.selection), [.systemDefault, builtIn.selection, headset.selection, hearingAid.selection])
        XCTAssertEqual(
            AudioDevicePickerOption.options(devices: devices, keeping: .systemDefault).map(\.title),
            ["System Default", "MacBook Microphone", "JBL Tour Pro 3", "LE Headset"],
            "output pickers are unmarked"
        )
        XCTAssertEqual(
            AudioDevicePickerOption.options(
                devices: [builtIn],
                keeping: .device(uid: "gone", name: "AirPods"),
                marksBluetooth: true
            ).map(\.title),
            ["System Default", "MacBook Microphone", "AirPods (Not Connected)"],
            "a device that is not connected has no transport to show"
        )
    }

    func testDeckOutputComparesDevicesByUID() {
        XCTAssertEqual(
            DeckAudioOutput.device(uid: "usb", name: "USB Audio"),
            DeckAudioOutput(.device(uid: "usb", name: "Renamed"))
        )
        XCTAssertNotEqual(DeckAudioOutput.appDefault, .systemDefault)
        XCTAssertEqual(DeckAudioOutput(.systemDefault), .systemDefault)
        XCTAssertNil(DeckAudioOutput.appDefault.selection)
    }
}

/// Decks play to the system default while their output device is missing
/// and switch back when it reconnects, without clearing the selection.
@MainActor
final class AudioOutputRouterTests: XCTestCase {
    private let speakers = AudioDeviceInfo(
        id: 10, uid: "speakers", name: "MacBook Speakers", inputChannelCount: 0, outputChannelCount: 2
    )
    private let usbMic = AudioDeviceInfo(
        id: 11, uid: "usb-mic", name: "USB Mic", inputChannelCount: 1, outputChannelCount: 0
    )
    private let airpods = AudioDeviceSelection.device(uid: "airpods", name: "AirPods")

    private func airpodsDevice(id: AudioDeviceID) -> AudioDeviceInfo {
        AudioDeviceInfo(id: id, uid: "airpods", name: "AirPods", inputChannelCount: 1, outputChannelCount: 2)
    }

    private func snapshot(_ devices: [AudioDeviceInfo], defaultOutput: AudioDeviceID?) -> AudioDeviceSnapshot {
        AudioDeviceSnapshot(devices: devices, defaultOutputDeviceID: defaultOutput)
    }

    func testMissingOutputPlaysToSystemDefaultAndSwitchesBackOnReconnect() {
        var applied: [AudioDeviceID?] = []
        let router = AudioOutputRouter { deviceID, _ in applied.append(deviceID) }

        router.apply(airpods, snapshot: snapshot([speakers, airpodsDevice(id: 20)], defaultOutput: 20))
        XCTAssertEqual(applied, [20])

        // Disconnected: the system default, and the selection is unchanged.
        router.update(airpods, snapshot: snapshot([speakers], defaultOutput: 10))
        XCTAssertEqual(applied, [20, nil])
        XCTAssertEqual(router.appliedTarget, .fallback(defaultOutputDeviceID: 10))

        // An unrelated device change leaves the engine alone.
        router.update(airpods, snapshot: snapshot([speakers, usbMic], defaultOutput: 10))
        XCTAssertEqual(applied, [20, nil])

        // Reconnected under a new ID: back to the selected device.
        router.update(airpods, snapshot: snapshot([speakers, usbMic, airpodsDevice(id: 33)], defaultOutput: 33))
        XCTAssertEqual(applied, [20, nil, 33])
        XCTAssertEqual(router.appliedTarget, .device(33))
    }

    func testMissingOutputFollowsDefaultChangesWhileFallingBack() {
        var applied: [AudioDeviceID?] = []
        let router = AudioOutputRouter { deviceID, _ in applied.append(deviceID) }

        // The default can still name the departed device when the list
        // changes; the default's own change applies the system default again.
        router.apply(airpods, snapshot: snapshot([speakers], defaultOutput: 20))
        router.update(airpods, snapshot: snapshot([speakers], defaultOutput: 10))

        XCTAssertEqual(applied, [nil, nil])
    }

    func testOutputSelectionAppliesOnceTheDeviceListArrives() {
        var applied: [AudioDeviceID?] = []
        let router = AudioOutputRouter { deviceID, _ in applied.append(deviceID) }

        router.apply(airpods, snapshot: nil)
        XCTAssertEqual(applied, [], "the engine keeps the device it started with")
        XCTAssertNil(router.appliedTarget)

        router.update(airpods, snapshot: snapshot([speakers, airpodsDevice(id: 20)], defaultOutput: 10))
        XCTAssertEqual(applied, [20])
    }

    func testSystemDefaultAndUnchangedSelectionsDoNotReapply() {
        var applied: [AudioDeviceID?] = []
        let router = AudioOutputRouter { deviceID, _ in applied.append(deviceID) }

        router.apply(.systemDefault, snapshot: nil)
        router.update(.systemDefault, snapshot: snapshot([speakers], defaultOutput: 10))
        router.update(.systemDefault, snapshot: snapshot([speakers, usbMic], defaultOutput: 11))
        XCTAssertEqual(applied, [nil])

        let devices = snapshot([speakers, airpodsDevice(id: 20)], defaultOutput: 10)
        router.update(airpods, snapshot: devices)
        router.update(.device(uid: "airpods", name: "Renamed AirPods"), snapshot: devices)
        XCTAssertEqual(applied, [nil, 20])

        // A newly loaded engine always gets the device.
        router.apply(airpods, snapshot: devices)
        XCTAssertEqual(applied, [nil, 20, 20])
    }

    func testOutputSelectionNeedsADeviceWithOutputChannels() {
        var applied: [AudioDeviceID?] = []
        let router = AudioOutputRouter { deviceID, _ in applied.append(deviceID) }

        router.apply(.device(uid: "usb-mic", name: "USB Mic"), snapshot: snapshot([speakers, usbMic], defaultOutput: 10))

        XCTAssertEqual(applied, [nil])
        XCTAssertEqual(router.appliedTarget, .fallback(defaultOutputDeviceID: 10))
    }
}

/// A deck's output menu and Settings are user choices and always apply,
/// so choosing the current output again re-applies it. Device list changes
/// apply only what they changed, and a refreshed name applies nothing.
@MainActor
final class DeckAudioOutputControllerTests: XCTestCase {
    private let speakers = AudioDeviceInfo(
        id: 10, uid: "speakers", name: "MacBook Speakers", inputChannelCount: 0, outputChannelCount: 2
    )
    private let usbMic = AudioDeviceInfo(
        id: 11, uid: "usb-mic", name: "USB Mic", inputChannelCount: 1, outputChannelCount: 0
    )
    private let airpods = AudioDeviceSelection.device(uid: "airpods", name: "AirPods")

    private var devices: CurrentValueSubject<AudioDeviceSnapshot?, Never>!
    private var appDefault: CurrentValueSubject<AudioDeviceSelection, Never>!
    private var outputs: DeckOutputSelections!
    private var applied: [AudioDeviceID?] = []
    private var appliedOnlyIfNeeded: [Bool] = []

    override func setUp() async throws {
        try await super.setUp()
        devices = CurrentValueSubject(snapshot([speakers, airpodsDevice(id: 20)]))
        appDefault = CurrentValueSubject(.systemDefault)
        outputs = DeckOutputSelections()
        applied = []
    }

    private func makeController() -> DeckAudioOutputController {
        DeckAudioOutputController(
            deviceSnapshots: devices.eraseToAnyPublisher(),
            appDefault: appDefault.eraseToAnyPublisher(),
            outputs: outputs
        ) { [weak self] deviceID, onlyIfNeeded in
            self?.applied.append(deviceID)
            self?.appliedOnlyIfNeeded.append(onlyIfNeeded)
        }
    }

    private func airpodsDevice(id: AudioDeviceID) -> AudioDeviceInfo {
        AudioDeviceInfo(id: id, uid: "airpods", name: "AirPods", inputChannelCount: 1, outputChannelCount: 2)
    }

    private func snapshot(_ list: [AudioDeviceInfo], defaultOutput: AudioDeviceID? = 10) -> AudioDeviceSnapshot {
        AudioDeviceSnapshot(devices: list, defaultOutputDeviceID: defaultOutput)
    }

    func testChoosingTheCurrentOutputAgainReappliesIt() {
        let controller = makeController()
        XCTAssertEqual(applied, [], "subscribing applies nothing before the engine exists")

        controller.select(DeckAudioOutput(airpods))
        controller.select(DeckAudioOutput(airpods))
        XCTAssertEqual(applied, [20, 20])

        controller.select(.systemDefault)
        controller.select(.systemDefault)
        XCTAssertEqual(applied, [20, 20, nil, nil])

        controller.engineCreated()
        XCTAssertEqual(applied, [20, 20, nil, nil, nil])
        XCTAssertEqual(appliedOnlyIfNeeded, [false, false, false, false, true],
                       "only a new engine, which started on its device, may skip it")
    }

    func testDeviceListChangesApplyOnlyWhatChanged() {
        let controller = makeController()
        controller.select(DeckAudioOutput(airpods))
        XCTAssertEqual(applied, [20])

        devices.send(snapshot([speakers, airpodsDevice(id: 20), usbMic]))
        XCTAssertEqual(applied, [20], "an unrelated device came and went")

        devices.send(snapshot([speakers, usbMic]))
        XCTAssertEqual(applied, [20, nil], "disconnected: the system default")
        XCTAssertEqual(controller.selection, airpods, "the selection is kept")

        devices.send(snapshot([speakers, usbMic, airpodsDevice(id: 33)]))
        XCTAssertEqual(applied, [20, nil, 33], "reconnected under a new ID")

        controller.stop()
        devices.send(snapshot([speakers]))
        XCTAssertEqual(applied, [20, nil, 33])
    }

    func testSettingsOutputAppliesWhileTheDeckFollowsIt() {
        let controller = makeController()
        controller.engineCreated()
        XCTAssertEqual(applied, [nil])

        appDefault.send(airpods)
        XCTAssertEqual(applied, [nil, 20])
        XCTAssertEqual(controller.selection, airpods)

        appDefault.send(airpods)
        XCTAssertEqual(applied, [nil, 20, 20], "choosing it again in Settings re-applies it")

        // AppSettings saving the device's current name is not a new choice.
        appDefault.send(.device(uid: "airpods", name: "Bada's AirPods"))
        XCTAssertEqual(applied, [nil, 20, 20])
        XCTAssertEqual(controller.selection.name, "Bada's AirPods")

        // A deck with its own output ignores Settings.
        controller.select(.systemDefault)
        appDefault.send(.device(uid: "speakers", name: "MacBook Speakers"))
        XCTAssertEqual(applied, [nil, 20, 20, nil])

        controller.select(.appDefault)
        XCTAssertEqual(applied, [nil, 20, 20, nil, 10])
    }

    /// Auto Sync reads where every open deck plays (vjdeck/app#16), loaded
    /// or not, from its own queue.
    func testDeckOutputIsListedForAutoSyncUntilTheDeckStops() {
        appDefault.send(airpods)
        let first = makeController()
        var second: DeckAudioOutputController? = makeController()
        XCTAssertEqual(outputs.selections(), [airpods, airpods], "both decks follow Settings")

        second?.select(.systemDefault)
        appDefault.send(.device(uid: "speakers", name: "MacBook Speakers"))
        XCTAssertEqual(outputs.selections().map(\.uid), ["speakers", nil])

        first.select(DeckAudioOutput(airpods))
        XCTAssertEqual(outputs.selections(), [airpods, .systemDefault])

        second = nil
        XCTAssertEqual(outputs.selections(), [airpods], "a released deck is gone")
        first.stop()
        XCTAssertEqual(outputs.selections(), [])
        first.select(.systemDefault)
        XCTAssertEqual(outputs.selections(), [], "a stopped deck stays gone")
    }

    /// Auto Sync checks its microphone again whenever a deck may play to
    /// another device: a new choice, a deck coming or going, its device
    /// connecting or disconnecting, or a new system default output.
    func testAutoSyncHearsWhenADeckMayPlayElsewhere() {
        let changes = ChangeCounter()
        let observer = outputs.addObserver { changes.increment() }
        let controller = makeController()
        XCTAssertEqual(changes.count, 1, "a new deck")

        controller.select(DeckAudioOutput(airpods))
        controller.select(DeckAudioOutput(airpods))
        XCTAssertEqual(changes.count, 2, "choosing the same output again changes nothing")

        devices.send(snapshot([speakers, airpodsDevice(id: 20), usbMic]))
        XCTAssertEqual(changes.count, 2, "an unrelated device came")
        devices.send(snapshot([speakers, usbMic]))
        XCTAssertEqual(changes.count, 3, "the deck's device disconnected")
        devices.send(snapshot([speakers, usbMic, airpodsDevice(id: 33)]))
        XCTAssertEqual(changes.count, 4, "and reconnected")

        controller.select(.systemDefault)
        XCTAssertEqual(changes.count, 5)
        devices.send(snapshot([speakers, usbMic, airpodsDevice(id: 33)], defaultOutput: 33))
        XCTAssertEqual(changes.count, 6, "the system default output changed")
        devices.send(snapshot([speakers, airpodsDevice(id: 33)], defaultOutput: 33))
        XCTAssertEqual(changes.count, 6)

        controller.stop()
        XCTAssertEqual(changes.count, 7, "the deck stopped")
        devices.send(snapshot([speakers], defaultOutput: 10))
        controller.stop()
        XCTAssertEqual(changes.count, 7)

        outputs.removeObserver(observer)
        _ = makeController()
        XCTAssertEqual(changes.count, 7, "a removed observer hears nothing")
    }
}

@MainActor
final class AudioDeviceMonitorTests: XCTestCase {
    func testMonitorPublishesDeviceListsQueriedOffTheMainThread() async throws {
        let query = FakeAudioDeviceQuery(
            [.init(id: 10, uid: "speakers", name: "MacBook Speakers", outputChannels: 2)],
            defaultOutputDeviceID: 10
        )
        let monitor = AudioDeviceMonitor(directory: AudioDeviceDirectory(query: query), observesSystemChanges: false)

        try await waitUntil { monitor.snapshot != nil }
        XCTAssertEqual(monitor.snapshot?.outputDevices.map(\.uid), ["speakers"])

        query.add(.init(id: 20, uid: "airpods", name: "AirPods", inputChannels: 1, outputChannels: 2))
        monitor.refresh()

        try await waitUntil { monitor.snapshot?.devices.count == 2 }
        XCTAssertEqual(monitor.snapshot?.inputDevices.map(\.uid), ["airpods"])
        XCTAssertEqual(query.mainThreadCalls, 0)
    }

    /// A device can join the list before its streams are published, and no
    /// further list change follows. A list change therefore queries again
    /// after 1 and 3 seconds; a newer change replaces those follow-ups.
    func testDeviceListChangeRefreshesAgainLater() async throws {
        let query = FakeAudioDeviceQuery(
            [.init(id: 10, uid: "speakers", name: "MacBook Speakers", outputChannels: 2)],
            defaultOutputDeviceID: 10
        )
        let followUps = FollowUpRecorder()
        let monitor = AudioDeviceMonitor(
            directory: AudioDeviceDirectory(query: query),
            observesSystemChanges: false,
            scheduleFollowUp: followUps.schedule
        )
        try await waitUntil { monitor.snapshot != nil }

        // The headset is listed and made the default, but its streams are
        // not ready yet.
        query.add(.init(id: 20, uid: "headset", name: "Headset"))
        query.setDefaultOutputDeviceID(20)
        monitor.deviceListChanged()
        XCTAssertEqual(followUps.delays, [1, 3])
        try await waitUntil { monitor.snapshot?.defaultOutputDeviceID == 20 }
        XCTAssertEqual(monitor.snapshot?.devices.map(\.uid), ["speakers"])

        query.add(.init(id: 20, uid: "headset", name: "Headset", inputChannels: 1, outputChannels: 2))
        try XCTUnwrap(followUps.work.first).perform()
        try await waitUntil { monitor.snapshot?.devices.count == 2 }
        XCTAssertEqual(monitor.snapshot?.outputDevices.map(\.uid), ["speakers", "headset"])

        let first = followUps.work
        monitor.deviceListChanged()
        XCTAssertTrue(first.allSatisfy(\.isCancelled))
        XCTAssertEqual(followUps.delays, [1, 3, 1, 3])
        XCTAssertEqual(followUps.work.last?.isCancelled, false)
        XCTAssertEqual(query.mainThreadCalls, 0)
    }

    private final class FollowUpRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var scheduled: [(delay: TimeInterval, work: DispatchWorkItem)] = []

        var schedule: AudioDeviceRefreshScheduler {
            { [self] delay, work in
                lock.lock()
                scheduled.append((delay, work))
                lock.unlock()
            }
        }

        var delays: [TimeInterval] {
            lock.lock()
            defer { lock.unlock() }
            return scheduled.map(\.delay)
        }

        var work: [DispatchWorkItem] {
            lock.lock()
            defer { lock.unlock() }
            return scheduled.map(\.work)
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !condition() {
            guard Date() < deadline else {
                return XCTFail("Timed out waiting for the device monitor")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Counts calls from any thread.
private final class ChangeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func increment() {
        lock.lock()
        value += 1
        lock.unlock()
    }
}
