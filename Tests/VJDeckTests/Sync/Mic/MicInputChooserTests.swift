import CoreAudio
import XCTest

/// Auto Sync's System Default never silently opens the microphone of a
/// Bluetooth headset a deck plays to (vjdeck/app#16): that switches the
/// headset to its call profile, which drops deck audio on it to call quality.
final class MicInputChooserTests: XCTestCase {
    private typealias Device = FakeAudioDeviceQuery.Device
    private typealias Facts = MicInputChooser.DeviceFacts

    // As on a MacBook Air with a JBL Tour Pro 3 connected.
    private static let builtInMic = Device(
        id: 96, uid: "BuiltInMicrophoneDevice", name: "MacBook Air Microphone", inputChannels: 1,
        transportType: kAudioDeviceTransportTypeBuiltIn, relatedDeviceIDs: [101, 96]
    )
    private static let builtInSpeakers = Device(
        id: 101, uid: "BuiltInSpeakerDevice", name: "MacBook Air Speakers", outputChannels: 2,
        transportType: kAudioDeviceTransportTypeBuiltIn, relatedDeviceIDs: [101, 96]
    )
    private static let headsetMic = Device(
        id: 120, uid: "50-1B-6A-3B-4D-71:input", name: "JBL Tour Pro 3", inputChannels: 1,
        transportType: kAudioDeviceTransportTypeBluetooth
    )
    private static let headsetOutput = Device(
        id: 121, uid: "50-1B-6A-3B-4D-71:output", name: "JBL Tour Pro 3", outputChannels: 2,
        transportType: kAudioDeviceTransportTypeBluetooth
    )
    private static let otherHeadsetMic = Device(
        id: 140, uid: "AA-BB-CC-DD-EE-FF:input", name: "AirPods", inputChannels: 1,
        transportType: kAudioDeviceTransportTypeBluetooth
    )
    private static let otherHeadsetOutput = Device(
        id: 141, uid: "AA-BB-CC-DD-EE-FF:output", name: "AirPods", outputChannels: 2,
        transportType: kAudioDeviceTransportTypeBluetooth
    )
    private static let usbMic = Device(
        id: 130, uid: "AppleUSBAudioEngine:Mic:1", name: "USB Mic", inputChannels: 1,
        transportType: kAudioDeviceTransportTypeUSB
    )
    private static let loopback = Device(
        id: 138, uid: "BlackHole16ch_UID", name: "BlackHole 16ch", inputChannels: 16, outputChannels: 16,
        transportType: kAudioDeviceTransportTypeVirtual
    )
    private static let aggregate = Device(
        id: 150, uid: "aggregate-1", name: "Aggregate Device", inputChannels: 2, outputChannels: 2,
        transportType: kAudioDeviceTransportTypeAggregate
    )

    private static let headset = AudioDeviceSelection.device(uid: headsetMic.uid, name: headsetMic.name)

    private static func output(_ device: Device) -> AudioDeviceSelection {
        .device(uid: device.uid, name: device.name)
    }

    private func makeChooser(
        _ devices: [Device],
        defaultInput: Device?,
        defaultOutput: Device? = headsetOutput,
        decks: DeckOutputSelections,
        lidClosed: Bool = false
    ) -> (MicInputChooser, FakeAudioDeviceQuery) {
        let query = FakeAudioDeviceQuery(
            devices,
            defaultInputDeviceID: defaultInput?.id,
            defaultOutputDeviceID: defaultOutput?.id
        )
        let chooser = MicInputChooser(
            directory: AudioDeviceDirectory(query: query),
            deckOutputs: { decks.selections() },
            builtInMicrophoneIsOff: { lidClosed }
        )
        return (chooser, query)
    }

    private func deckOutputs(_ selections: AudioDeviceSelection...) -> DeckOutputSelections {
        let decks = DeckOutputSelections()
        selections.forEach { _ = decks.add($0) }
        return decks
    }

    // MARK: - System Default

    func testSystemDefaultOpensTheBuiltInMicrophoneInPlaceOfTheDecksHeadsetMicrophone() {
        let devices = [
            Self.loopback, Self.usbMic, Self.headsetMic, Self.builtInMic, Self.builtInSpeakers, Self.headsetOutput
        ]
        let deckSetups: [DeckOutputSelections] = [
            deckOutputs(.systemDefault),
            deckOutputs(Self.output(Self.headsetOutput)),
            deckOutputs(Self.output(Self.builtInSpeakers), .systemDefault)
        ]
        for (index, decks) in deckSetups.enumerated() {
            let (chooser, _) = makeChooser(devices, defaultInput: Self.headsetMic, decks: decks)

            let choice = chooser.choose(.systemDefault)

            XCTAssertEqual(
                choice,
                MicInputChoice(uid: Self.builtInMic.uid, skippedUID: Self.headsetMic.uid),
                "the built-in microphone comes before other inputs (setup \(index))"
            )
            XCTAssertEqual(choice.notice, .headsetMicrophoneSkipped)
        }

        let notice = MicInputNotice.headsetMicrophoneSkipped
        XCTAssertEqual(notice.message, "Skipped the headset microphone to keep deck audio quality")
        XCTAssertFalse(notice.isWarning)
    }

    func testSystemDefaultOpensTheHeadsetMicrophoneWhileNoDeckPlaysToThatHeadset() {
        let devices = [
            Self.builtInMic, Self.builtInSpeakers, Self.headsetMic, Self.headsetOutput, Self.otherHeadsetOutput
        ]
        let deckSetups: [DeckOutputSelections] = [
            deckOutputs(Self.output(Self.builtInSpeakers)),
            deckOutputs(Self.output(Self.otherHeadsetOutput)),
            deckOutputs()
        ]
        for (index, decks) in deckSetups.enumerated() {
            let (chooser, _) = makeChooser(devices, defaultInput: Self.headsetMic, decks: decks)

            XCTAssertEqual(chooser.choose(.systemDefault), MicInputChoice(uid: Self.headsetMic.uid), "setup \(index)")
        }
    }

    /// Decks play to the system default while their device is missing, as
    /// AudioOutputTarget routes them, and so does a "device" without outputs.
    func testDeckOutputThatIsNotConnectedCountsAsTheSystemDefaultOutput() {
        let devices = [Self.builtInMic, Self.headsetMic, Self.headsetOutput]
        for selection in [AudioDeviceSelection.device(uid: "gone", name: "Gone"), Self.output(Self.builtInMic)] {
            let (chooser, _) = makeChooser(devices, defaultInput: Self.headsetMic, decks: deckOutputs(selection))

            XCTAssertEqual(
                chooser.choose(.systemDefault),
                MicInputChoice(uid: Self.builtInMic.uid, skippedUID: Self.headsetMic.uid),
                "\(selection)"
            )
        }
    }

    /// Without a built-in microphone (a Mac mini, say), another physical
    /// input stands in; Bluetooth, virtual and aggregate inputs never do.
    func testAnotherPhysicalInputStandsInWithoutABuiltInMicrophone() {
        let devices = [
            Self.otherHeadsetMic, Self.loopback, Self.aggregate, Self.headsetMic, Self.usbMic, Self.headsetOutput
        ]
        let (chooser, _) = makeChooser(devices, defaultInput: Self.headsetMic, decks: deckOutputs(.systemDefault))

        XCTAssertEqual(
            chooser.choose(.systemDefault),
            MicInputChoice(uid: Self.usbMic.uid, skippedUID: Self.headsetMic.uid)
        )
    }

    /// A MacBook disconnects its microphone while the lid is closed, so a
    /// closed MacBook driving an external display never listens to silence.
    func testBuiltInMicrophoneDoesNotStandInWhileTheLidIsClosed() {
        let withUSB = [Self.builtInMic, Self.builtInSpeakers, Self.headsetMic, Self.headsetOutput, Self.usbMic]
        let (closed, _) = makeChooser(
            withUSB, defaultInput: Self.headsetMic, decks: deckOutputs(.systemDefault), lidClosed: true
        )
        XCTAssertEqual(
            closed.choose(.systemDefault),
            MicInputChoice(uid: Self.usbMic.uid, skippedUID: Self.headsetMic.uid)
        )

        let (open, _) = makeChooser(withUSB, defaultInput: Self.headsetMic, decks: deckOutputs(.systemDefault))
        XCTAssertEqual(
            open.choose(.systemDefault),
            MicInputChoice(uid: Self.builtInMic.uid, skippedUID: Self.headsetMic.uid),
            "the built-in microphone comes first while the lid is open"
        )

        let builtInOnly = [Self.builtInMic, Self.builtInSpeakers, Self.headsetMic, Self.headsetOutput]
        let (closedBuiltInOnly, _) = makeChooser(
            builtInOnly, defaultInput: Self.headsetMic, decks: deckOutputs(.systemDefault), lidClosed: true
        )
        XCTAssertEqual(
            closedBuiltInOnly.choose(.systemDefault),
            MicInputChoice(uid: Self.headsetMic.uid, isDeckHeadsetMicrophone: true)
        )

        let (closedNoHeadset, _) = makeChooser(
            builtInOnly, defaultInput: Self.builtInMic, decks: deckOutputs(.systemDefault), lidClosed: true
        )
        XCTAssertEqual(
            closedNoHeadset.choose(.systemDefault),
            MicInputChoice(uid: Self.builtInMic.uid),
            "the default input opens as before when there is nothing to skip"
        )
    }

    func testHeadsetMicrophoneOpensWithAWarningWhenNoInputCanStandIn() {
        let devices = [Self.loopback, Self.otherHeadsetMic, Self.headsetMic, Self.headsetOutput, Self.builtInSpeakers]
        let (chooser, _) = makeChooser(devices, defaultInput: Self.headsetMic, decks: deckOutputs(.systemDefault))

        let choice = chooser.choose(.systemDefault)

        XCTAssertEqual(choice, MicInputChoice(uid: Self.headsetMic.uid, isDeckHeadsetMicrophone: true))
        XCTAssertEqual(choice.notice, .headsetMicrophoneInUse)
        XCTAssertEqual(
            choice.notice?.message,
            "Using the headset microphone: deck audio on it drops to call quality"
        )
        XCTAssertEqual(choice.notice?.isWarning, true)
    }

    func testSystemDefaultWithoutADefaultInputChoosesNothing() {
        let (chooser, _) = makeChooser([Self.builtInMic], defaultInput: nil, decks: deckOutputs(.systemDefault))

        XCTAssertEqual(chooser.choose(.systemDefault), MicInputChoice(uid: nil))
        XCTAssertNil(chooser.choose(.systemDefault).notice)
    }

    /// A capture that follows the system default chooses again after every
    /// default input change. A headset that connects and becomes the default
    /// input is skipped while a deck plays to it, so capture stays on the
    /// built-in microphone without a restart.
    func testChoosingAgainAfterADefaultInputChangeAppliesTheRule() {
        let decks = DeckOutputSelections()
        let deck = decks.add(.systemDefault)
        let (chooser, query) = makeChooser(
            [Self.builtInMic, Self.builtInSpeakers],
            defaultInput: Self.builtInMic,
            defaultOutput: Self.builtInSpeakers,
            decks: decks
        )
        let opened = chooser.choose(.systemDefault)
        XCTAssertEqual(opened, MicInputChoice(uid: Self.builtInMic.uid))

        // macOS makes a newly connected headset the default input and output.
        query.add(Self.headsetMic)
        query.add(Self.headsetOutput)
        query.setDefaultInputDeviceID(Self.headsetMic.id)
        query.setDefaultOutputDeviceID(Self.headsetOutput.id)
        let afterConnect = chooser.choose(.systemDefault)
        XCTAssertEqual(afterConnect, MicInputChoice(uid: Self.builtInMic.uid, skippedUID: Self.headsetMic.uid))
        XCTAssertFalse(
            Self.needsRestart(opened: Self.builtInMic.uid, current: afterConnect),
            "the capture keeps the built-in microphone"
        )

        // The deck moving to the speakers frees the headset microphone.
        decks.update(deck, to: Self.output(Self.builtInSpeakers))
        let afterMove = chooser.choose(.systemDefault)
        XCTAssertEqual(afterMove, MicInputChoice(uid: Self.headsetMic.uid))
        XCTAssertTrue(Self.needsRestart(opened: Self.builtInMic.uid, current: afterMove))
        decks.update(deck, to: .systemDefault)

        // The headset disconnects; the default input is the built-in one again.
        query.remove(uid: Self.headsetMic.uid)
        query.remove(uid: Self.headsetOutput.uid)
        query.setDefaultInputDeviceID(Self.builtInMic.id)
        query.setDefaultOutputDeviceID(Self.builtInSpeakers.id)
        let afterDisconnect = chooser.choose(.systemDefault)
        XCTAssertEqual(afterDisconnect, MicInputChoice(uid: Self.builtInMic.uid))
        XCTAssertFalse(Self.needsRestart(opened: Self.builtInMic.uid, current: afterDisconnect))
    }

    // MARK: - Selected microphone

    func testSelectedHeadsetMicrophoneOpensAsChosenWithAWarningWhileADeckPlaysToTheHeadset() {
        let devices = [Self.builtInMic, Self.builtInSpeakers, Self.headsetMic, Self.headsetOutput]
        let (chooser, _) = makeChooser(devices, defaultInput: Self.builtInMic, decks: deckOutputs(.systemDefault))

        let choice = chooser.choose(Self.headset)
        XCTAssertEqual(choice, MicInputChoice(uid: Self.headsetMic.uid, isDeckHeadsetMicrophone: true))
        XCTAssertEqual(choice.notice, .headsetMicrophoneInUse)

        let (elsewhere, _) = makeChooser(
            devices, defaultInput: Self.builtInMic, decks: deckOutputs(Self.output(Self.builtInSpeakers))
        )
        XCTAssertEqual(elsewhere.choose(Self.headset), MicInputChoice(uid: Self.headsetMic.uid))

        let builtIn = AudioDeviceSelection.device(uid: Self.builtInMic.uid, name: Self.builtInMic.name)
        XCTAssertEqual(chooser.choose(builtIn), MicInputChoice(uid: Self.builtInMic.uid))
        XCTAssertEqual(
            chooser.choose(.device(uid: "gone", name: "Gone")),
            MicInputChoice(uid: "gone"),
            "the service reports a selected microphone that is not connected"
        )
    }

    // MARK: - Same headset

    func testSameHeadsetIsFoundByRelatedDevicesOrUIDAddress() {
        let bluetooth = kAudioDeviceTransportTypeBluetooth
        let bluetoothLE = kAudioDeviceTransportTypeBluetoothLE
        func facts(_ id: AudioDeviceID, _ uid: String, _ transport: UInt32?, related: [AudioDeviceID] = []) -> Facts {
            Facts(id: id, uid: uid, transportType: transport, relatedDeviceIDs: related)
        }
        let same = MicInputChooser.isSameHeadset

        // The UIDs share the headset's address.
        let jblInput = facts(120, "50-1B-6A-3B-4D-71:input", bluetooth)
        XCTAssertTrue(same(jblInput, facts(121, "50-1B-6A-3B-4D-71:output", bluetooth)))
        XCTAssertFalse(same(jblInput, facts(141, "AA-BB-CC-DD-EE-FF:output", bluetooth)), "another headset")
        XCTAssertFalse(same(jblInput, facts(101, "BuiltInSpeakerDevice", kAudioDeviceTransportTypeBuiltIn)))

        // Either device names the other as related.
        let relatedInput = facts(7, "bt-headset-in", bluetooth, related: [7, 8])
        XCTAssertTrue(same(relatedInput, facts(8, "bt-headset-out", bluetooth)))
        XCTAssertTrue(same(facts(7, "bt-headset-in", bluetooth), facts(8, "bt-headset-out", bluetooth, related: [7, 8])))
        XCTAssertFalse(same(facts(7, "bt-headset-in", bluetooth, related: [7]), facts(9, "bt-other-out", bluetooth)))

        // Bluetooth LE headsets, and a headset that is one device.
        XCTAssertTrue(same(facts(30, "le-hearing-aid", bluetoothLE, related: [30, 31]), facts(31, "le-out", bluetoothLE)))
        XCTAssertTrue(same(facts(32, "11-22-33:input", bluetoothLE), facts(33, "11-22-33:output", bluetoothLE)))
        XCTAssertTrue(same(facts(40, "single-device", bluetooth), facts(40, "single-device", bluetooth)))

        // Only Bluetooth microphones switch their headset's profile; the
        // built-in microphone and speakers are related devices too.
        XCTAssertFalse(same(
            facts(96, "BuiltInMicrophoneDevice", kAudioDeviceTransportTypeBuiltIn, related: [101, 96]),
            facts(101, "BuiltInSpeakerDevice", kAudioDeviceTransportTypeBuiltIn, related: [101, 96])
        ))
        XCTAssertFalse(same(
            facts(50, "AppleUSBAudioEngine:Vendor:1", kAudioDeviceTransportTypeUSB),
            facts(51, "AppleUSBAudioEngine:Vendor:1:output", kAudioDeviceTransportTypeUSB)
        ))
        XCTAssertFalse(same(facts(60, "bt-in", nil, related: [60, 61]), facts(61, "bt-out", bluetooth)), "unreadable transport")

        // UIDs without an address before a colon never match by UID.
        XCTAssertFalse(same(facts(70, "headset", bluetooth), facts(71, "headset", bluetooth)))
        XCTAssertFalse(same(facts(72, ":input", bluetooth), facts(73, ":output", bluetooth)))
        XCTAssertEqual(MicInputChooser.headsetAddress("50-1B-6A-3B-4D-71:input"), "50-1B-6A-3B-4D-71")
        XCTAssertEqual(MicInputChooser.headsetAddress("a:b:c"), "a:b")
        XCTAssertNil(MicInputChooser.headsetAddress("BuiltInMicrophoneDevice"))
        XCTAssertNil(MicInputChooser.headsetAddress(":input"))
    }

    func testOnlyPhysicalNonBluetoothInputsCanStandIn() {
        let allowed: [UInt32?] = [
            kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt,
            kAudioDeviceTransportTypePCI, kAudioDeviceTransportTypeContinuityCaptureWired,
            kAudioDeviceTransportTypeContinuityCaptureWireless
        ]
        let refused: [UInt32?] = [
            kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE,
            kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate,
            kAudioDeviceTransportTypeAutoAggregate, kAudioDeviceTransportTypeUnknown, nil
        ]
        for transport in allowed {
            XCTAssertTrue(MicInputChooser.canStandIn(transport), "\(String(describing: transport))")
        }
        for transport in refused {
            XCTAssertFalse(MicInputChooser.canStandIn(transport), "\(String(describing: transport))")
        }
    }

    // MARK: - Helpers

    /// The real system default capture's restart decision.
    private static func needsRestart(opened: String, current: MicInputChoice) -> Bool {
        AVCaptureSessionMicBackend.configurationCheck(
            isRunning: true,
            hadRuntimeError: false,
            isDeviceConnected: true,
            openedDeviceUID: opened,
            followsSystemDefault: true,
            choice: current
        ).outcome == .restart
    }
}
