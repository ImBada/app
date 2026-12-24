import XCTest

/// Cue lists as CSV files: what an export writes, that an import gives the same cues back, and
/// what it takes from spreadsheets.
@MainActor
final class CueListCSVTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VJDeck-CueListCSVTests-\(UUID().uuidString)", isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        FXStorage.flush()
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private let header = "Time,Target,Action,Value,Name,Enabled,FPS"

    private func read(_ text: String, rate: TimecodeRate = .fps60, presets: [CuePreset] = []) throws -> CueListCSV.Contents {
        try CueListCSV.read(Data(text.utf8), rate: rate, presets: presets, directory: directory)
    }

    /// One row under the header, with only what is given.
    private func cue(_ row: String, presets: [CuePreset] = []) throws -> Cue {
        let contents = try read(header + "\n" + row, presets: presets)
        return try XCTUnwrap(contents.cues.first, contents.skipped.first?.text ?? "no row")
    }

    private func problem(_ row: String) throws -> String? {
        let contents = try read(header + "\n" + row)
        XCTAssertTrue(contents.cues.isEmpty)
        XCTAssertEqual(contents.skipped.map(\.row), [2])
        return contents.skipped.first?.text
    }

    private func written(_ cues: [Cue], rate: TimecodeRate = .fps60, presets: [CuePreset] = []) -> String {
        String(decoding: CueListCSV.data(for: CueList(name: "", source: .generated, cues: cues), rate: rate, presets: presets), as: UTF8.self)
    }

    private func makeFile(_ name: String) throws -> CueFile {
        let url = directory.appendingPathComponent(name)
        try Data().write(to: url)
        return try CueFile(url: url)
    }

    /// All a cue says, to compare those with other IDs and other bookmarks of the same file.
    private func summary(_ cue: Cue) -> [String] {
        [cue.isOn ? "on" : "off", "\(cue.time)", cue.target.path, cue.kind.rawValue, cue.name, cue.file?.lastKnownPath ?? "-",
         "\(cue.hotCue)", "\(cue.length)", "\(cue.opacity)", cue.preset.map { "\($0.id) \($0.name)" } ?? "-", "\(String(describing: cue.effect))"]
    }

    // MARK: Writing

    func testTheFileIsWordedAsTheWindow() throws {
        var play = Cue(time: 10, target: .deck(1), kind: .play)
        play.file = try makeFile("오프닝, \"1\".mp4")
        play.name = "시작"
        var fade = Cue(time: 5, target: .master, kind: .fadeToB)
        fade.length = .seconds(0.5)
        fade.isOn = false
        var opacity = Cue(time: 12.5, target: .layer(101), kind: .opacity)
        opacity.opacity = 0.35
        let folder = try XCTUnwrap(play.file?.resolve()).deletingLastPathComponent().path
        // In the order they run.
        XCTAssertEqual(written([play, fade, opacity]), """
        \u{FEFF}Enabled,Time,FPS,Target,Action,Value,Name\r
        No,00:00:05:00,60,Master,Fade to B,0.5 s,\r
        Yes,00:00:10:00,60,Deck 1,Play,"\(folder)/오프닝, ""1"".mp4",시작\r
        Yes,00:00:12:30,60,M1,Opacity,35%,\r

        """)
    }

    // The words are in files out there: when one changes here, the old one must still be read.
    func testTheWordsStay() {
        XCTAssertEqual(CueTarget.all.map(\.title), [
            "Deck 1", "Deck 2", "Deck 3", "Deck 4", "Master", "A/B", "Layer 1", "Layer 2", "Layer 3", "Layer 4",
            "M1", "M2", "M3", "M4", "M5", "M6", "M7", "M8", "Deck 1 FX", "Deck 2 FX", "Deck 3 FX", "Deck 4 FX",
            "M1 FX", "M2 FX", "M3 FX", "M4 FX", "M5 FX", "M6 FX", "M7 FX", "M8 FX", "Master FX",
        ])
        let cues = [CueTarget.deck(1), .master, .abLayer, .effects(.master)].flatMap { target in
            target.kinds.map { Cue(time: 0, target: target, kind: $0) }
        }
        let actions = written(cues).split(separator: "\r\n").dropFirst().map { String($0.split(separator: ",", omittingEmptySubsequences: false)[4]) }
        XCTAssertEqual(actions, ["Play", "Load", "Pause", "Cue", "Hot Cue", "Stop", "Fade to A", "Fade to B", "On", "Off", "Opacity",
                                 "Show", "Hide", "Opacity", "Preset", "On", "Off"])
    }

    // MARK: There and back

    func testEveryKindOfCueComesBackTheSame() throws {
        let file = try makeFile("클립;1 \"A\", B.mov")
        let presets = [CuePreset(id: UUID(), name: "Wash, wide"), CuePreset(id: UUID(), name: "None")]
        var cues: [Cue] = []
        func add(_ target: CueTarget, _ kind: Cue.Kind, _ change: (inout Cue) -> Void = { _ in }) {
            var cue = Cue(time: Double(cues.count) / 60, target: target, kind: kind)
            change(&cue)
            cues.append(cue)
        }
        for target in CueTarget.all {
            for kind in target.kinds { add(target, kind) }
        }
        add(.deck(2), .play) { $0.file = file }
        add(.deck(3), .load) { $0.file = CueFile(missing: URL(fileURLWithPath: "/Volumes/Not There/끝 .mov")) }
        for slot in 1...HotCueSlots.count { add(.deck(1), .hotCue) { $0.hotCue = slot } }
        for length in CueLength.all + [.seconds(0.1), .seconds(1.0 / 3), .beats(64)] { add(.master, .fadeToA) { $0.length = length } }
        for percent in 0...100 { add(.abLayer, .opacity) { $0.opacity = Float(percent) / 100 } }
        for preset in presets { add(.effects(.deck(101)), .preset) { $0.preset = preset } }
        for definition in FXDefinition.all {
            for number in [1, 2, 13] { add(.effects(.master), .on) { $0.effect = CueEffect(kindID: definition.id, number: number) } }
        }
        for name in [" both ends ", "say \"hi\"", "a,b;c\td", "두 줄\n이름", "\"", "=1+1", "e\u{301}, 한글"] { add(.master, .on) { $0.name = name } }
        add(.master, .off) { $0.isOn = false }

        let contents = try read(written(cues, presets: presets), presets: presets)
        XCTAssertEqual(contents.skipped, [])
        XCTAssertEqual(contents.missing.map(\.text), ["“/Volumes/Not There/끝 .mov” was not found"])
        XCTAssertEqual(contents.cues.map(summary), cues.map(summary))
    }

    func testTimesOfAnotherRateAreKeptToTheFrame() throws {
        let times = TimecodeRate.allCases.flatMap { rate in
            (0..<rate.rawValue).map { Timecode(seconds: 3600 + Double($0) / Double(rate.rawValue), rate: rate).seconds }
        } + [Timecode(text: "23:59:59:59", rate: .fps60)!.seconds]
        for rate in TimecodeRate.allCases {
            let contents = try read(written(times.map { Cue(time: $0) }, rate: rate), rate: .fps24)
            XCTAssertEqual(contents.cues.map(\.time), times.sorted())
        }
    }

    func testCuesOfOneTimeKeepTheirOrder() throws {
        var list = CueList(name: "", source: .timeOfDay)
        for (name, hour) in [("late", 1), ("b", 20), ("a", 20), ("early", 7)] {
            var cue = Cue(time: Double(hour) * 3600)
            cue.name = name
            list.cues.append(cue)
        }
        let data = CueListCSV.data(for: list, rate: .fps60, presets: [])
        let contents = try CueListCSV.read(data, rate: .fps60, presets: [], directory: directory)
        XCTAssertEqual(contents.cues.map(\.name), ["early", "b", "a", "late"])
    }

    func testAPresetGoesByTheNameItHasNow() throws {
        let id = UUID()
        var cue = Cue(time: 0, target: .effects(.master), kind: .preset)
        cue.preset = CuePreset(id: id, name: "Old")
        XCTAssertTrue(written([cue], presets: [CuePreset(id: id, name: "New")]).contains(",New,"))
        // Deleted: by the one it had.
        XCTAssertTrue(written([cue]).contains(",Old,"))
    }

    // MARK: What spreadsheets write

    func testLineEndsSeparatorsAndEncodings() throws {
        let rows = ["Name,Time,Target,Action", "\"첫, 큐\",00:00:01:00,Deck 1,Play", "", "둘,00:00:02:00,Master,→ A"]
        let text = rows.joined(separator: "\n")
        let korean = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosKorean.rawValue)))
        let files: [Data] = [
            Data(text.utf8),
            Data(("\u{FEFF}" + text.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n").utf8),
            Data(text.replacingOccurrences(of: "\n", with: "\r").utf8),
            Data(rows.map { $0.replacingOccurrences(of: ",", with: ";") }.joined(separator: "\r\n").replacingOccurrences(of: "첫;", with: "첫,").utf8),
            Data(rows.map { $0.replacingOccurrences(of: ",", with: "\t") }.joined(separator: "\n").replacingOccurrences(of: "첫\t", with: "첫,").utf8),
            try XCTUnwrap(text.data(using: korean)),
            try XCTUnwrap(text.data(using: .utf16)),
        ]
        for (index, file) in files.enumerated() {
            let contents = try CueListCSV.read(file, rate: .fps60, presets: [], directory: directory)
            XCTAssertEqual(contents.cues.map(\.name), ["첫, 큐", "둘"], "\(index)")
            XCTAssertEqual(contents.cues.map(\.kind), [.play, .fadeToA], "\(index)")
        }
    }

    func testColumnsInAnyOrderAndOthersBeside() throws {
        let contents = try read(",,,\nNote, action ,TARGET,time,\nx,play,deck1,00:00:01:00,\n,,,\n,PLAY,Deck 2,00:00:02:00")
        XCTAssertEqual(contents.cues.map(\.target), [.deck(1), .deck(2)])
        XCTAssertEqual(contents.cues.map(\.isOn), [true, true])
        XCTAssertEqual(contents.skipped, [])
    }

    func testARowNeedsNoFPS() throws {
        let contents = try read("Time,Target,Action,FPS\n00:00:01:12,Master,On,\n00:00:01:12,Master,On,48", rate: .fps24)
        XCTAssertEqual(contents.cues.map(\.time), [1.5, 1.25])
    }

    func testValues() throws {
        XCTAssertEqual(try cue("00:00:00:00,Master,Fade to A").length, .instant)
        XCTAssertEqual(try cue("00:00:00:00,Master,fadetoa,2s").length, .seconds(2))
        XCTAssertEqual(try cue("00:00:00:00,Master,Fade to A,1 beat").length, .beats(1))
        XCTAssertEqual(try cue("00:00:00:00,A/B,Opacity,33.5 %").opacity, 0.335)
        XCTAssertEqual(try cue("00:00:00:00,Master FX,On,blur 2").effect, CueEffect(kindID: "blur", number: 2))
        XCTAssertNil(try cue("00:00:00:00,Master FX,Off,All Effects").effect)
        XCTAssertNil(try cue("00:00:00:00,Master FX,Preset,None").preset)
        XCTAssertFalse(try cue("00:00:00:00,Deck 1,Stop,,,FALSE").isOn)
        let preset = CuePreset(id: UUID(), name: "Wash")
        XCTAssertEqual(try cue("00:00:00:00,Master FX,Preset,wash", presets: [preset]).preset, preset)
        XCTAssertEqual(try cue("00:00:00:00,Master FX,Preset,Gone", presets: [preset]).preset?.name, "Gone")
    }

    func testFilesByPath() throws {
        _ = try makeFile("a.mov")
        let there = directory.appendingPathComponent("a.mov").path
        // Beside the CSV file, too.
        for path in [there, "a.mov", URL(fileURLWithPath: there).absoluteString] {
            XCTAssertEqual(try cue("00:00:00:00,Deck 1,Play,\(path)").file?.resolve()?.lastPathComponent, "a.mov")
        }
        let missing = try XCTUnwrap(try cue("00:00:00:00,Deck 1,Play,b.mov").file)
        XCTAssertNil(missing.resolve())
        XCTAssertEqual(missing.name, "b.mov")
        // Saved and read again, and used once it is there.
        let saved = try JSONDecoder().decode(CueFile.self, from: JSONEncoder().encode(missing))
        XCTAssertEqual(saved, missing)
        _ = try makeFile("b.mov")
        XCTAssertEqual(saved.resolve()?.lastPathComponent, "b.mov")
    }

    func testSpacesAroundAPath() throws {
        let there = directory.appendingPathComponent("a.mov").path
        _ = try makeFile("a.mov")
        _ = try makeFile("end.mov ")
        XCTAssertEqual(try cue("00:00:00:00,Deck 1,Play, \(there) ").file?.resolve()?.lastPathComponent, "a.mov")
        XCTAssertEqual(try cue("00:00:00:00,Deck 1,Play,end.mov ").file?.resolve()?.lastPathComponent, "end.mov ")
        XCTAssertEqual(try cue("00:00:00:00,Deck 1,Play, /Volumes/Not There/a.mov ").file?.lastKnownPath, "/Volumes/Not There/a.mov")
    }

    // The disk gives "한" as three letters. `==` takes both for the same.
    func testPathsAreWrittenComposedAndSurviveAKoreanEncoding() throws {
        var cue = Cue(time: 0, target: .deck(1), kind: .play)
        cue.file = try makeFile("한글 영상.mp4")
        let text = written([cue])
        XCTAssertTrue(text.unicodeScalars.elementsEqual(text.precomposedStringWithCanonicalMapping.unicodeScalars))
        let korean = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosKorean.rawValue)))
        let data = try XCTUnwrap(String(text.dropFirst()).data(using: korean))
        let contents = try CueListCSV.read(data, rate: .fps60, presets: [], directory: directory)
        XCTAssertEqual(contents.missing, [])
        XCTAssertNotNil(contents.cues.first?.file?.resolve())
    }

    // ExFAT and HFS+ keep U+F9E1 and U+674E apart, though one is the other's canonical form.
    func testASingleCharacterOfAPathStaysAsItIs() {
        var cue = Cue(time: 0, target: .deck(1), kind: .play)
        cue.file = CueFile(missing: URL(fileURLWithPath: "/Volumes/USB/\u{F9E1}\u{1112}\u{1161}\u{11AB}.mov"))
        let scalars = written([cue]).unicodeScalars
        XCTAssertTrue(scalars.contains("\u{F9E1}") && scalars.contains("\u{D55C}"))
        XCTAssertFalse(scalars.contains("\u{674E}") || scalars.contains("\u{1112}"))
    }

    func testAGoneFileIsWrittenWithWhereItWas() throws {
        let file = try makeFile("gone.mov")
        let path = file.lastKnownPath
        try FileManager.default.removeItem(atPath: path)
        XCTAssertNil(file.resolve())
        XCTAssertEqual(file.lastKnownPath, path)
        XCTAssertTrue(path.hasSuffix("/gone.mov"))
    }

    // MARK: What is wrong

    func testRowsThatAreNoCueSayWhy() throws {
        XCTAssertEqual(try problem(",Deck 1,Play"), "no Time")
        for time in ["1:30", "00:01:30", "24:00:00:00", "00:00:00:60", "soon"] {
            XCTAssertEqual(try problem("\(time),Deck 1,Play"), "“\(time)” is not a time (HH:MM:SS:FF) at 60 fps")
        }
        XCTAssertEqual(try problem("00:00:00:00,Deck 1,Play,,,,29.97"), "“29.97” is not one of the timecode's frame rates")
        XCTAssertEqual(try problem("00:00:00:00,Deck 5,Play"), "“Deck 5” is not a target")
        XCTAssertEqual(try problem("00:00:00:00,Deck 1"), "no Action")
        XCTAssertEqual(try problem("00:00:00:00,A/B,Play"), "“Play” is not an action of A/B (Show, Hide, Opacity)")
        XCTAssertEqual(try problem("00:00:00:00,Deck 1,Hot Cue,9"), "“9” is not a hot cue (1–8)")
        XCTAssertEqual(try problem("00:00:00:00,Master,Fade to A,2"), "“2” is not a length, such as Instant, 2 s or 4 beats")
        for opacity in ["1", "101%", "nan%", "-1%"] {
            XCTAssertEqual(try problem("00:00:00:00,Master,Opacity,\(opacity)"), "“\(opacity)” is not an opacity (0%–100%)")
        }
        XCTAssertEqual(try problem("00:00:00:00,Master FX,On,Blurr"), "“Blurr” is not an effect")
        XCTAssertEqual(try problem("00:00:00:00,Deck 1,Play,,,maybe"), "Enabled is “maybe”, not Yes or No")
        XCTAssertEqual(try problem("00:00:00:00,Deck 1,Play,\(directory.path)"), "“\(directory.path)” is a folder")
    }

    func testRowsAreCountedAsASpreadsheetDoes() throws {
        let contents = try read(header + "\r\nx,Deck 1,Play\r\n\r\n00:00:01:00,Deck 1,Play,,\"two\r\nlines\"\r\ny,Deck 1,Play\r\n")
        XCTAssertEqual(contents.skipped.map(\.row), [2, 5])
        XCTAssertEqual(contents.cues.map(\.name), ["two\r\nlines"])
    }

    func testFilesThatAreNoCueList() {
        func problem(_ data: Data) -> CueListCSV.Problem? {
            do { _ = try CueListCSV.read(data, rate: .fps60, presets: [], directory: directory) } catch { return error as? CueListCSV.Problem }
            return nil
        }
        XCTAssertEqual(problem(Data()), .noHeader)
        XCTAssertEqual(problem(Data("Time,Target\n00:00:00:00,Deck 1".utf8)), .noHeader)
        XCTAssertEqual(problem(Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00])), .unreadable)
        XCTAssertEqual(problem(Data("\(header)\n00:00:00:00,Deck 1,Play,\"a.mov\n00:00:01:00,Deck 1,Play\n".utf8)), .openQuote(row: 2))
        XCTAssertThrowsError(try CueListCSV.read(contentsOf: directory, rate: .fps60, presets: [])) {
            XCTAssertEqual($0 as? CueListCSV.Problem, .unreadable)
        }
    }

    func testTheReportNamesTheRows() throws {
        func report(_ rows: [String]) throws -> CueListTransfer.Report? {
            .init(of: .success(try read(([header] + rows).joined(separator: "\n"))), fileName: "a.csv")
        }
        XCTAssertNil(try report(["00:00:00:00,Deck 1,Play"]))
        XCTAssertNil(try report([]))
        let mixed = try XCTUnwrap(try report(["00:00:00:00,Deck 1,Play", "x,Deck 1,Play", "00:00:00:00,Deck 1,Play,b.mov"]))
        XCTAssertEqual(mixed.title, "Imported 2 of 3 Cues")
        XCTAssertEqual(mixed.details, "Row 3 was left out: “x” is not a time (HH:MM:SS:FF) at 60 fps.\nRow 4: “b.mov” was not found. The cue is kept.")
        XCTAssertEqual(try report(["00:00:00:00,Deck 1,Play,b.mov"])?.title, "Imported 1 Cue")
        let none = try XCTUnwrap(try report(Array(repeating: "x,Deck 1,Play", count: 12)))
        XCTAssertEqual(none.title, "No Cues Imported")
        XCTAssertEqual(none.details.components(separatedBy: "\n").count, 10)
        XCTAssertTrue(none.details.hasSuffix("\nAnd 3 more."))
        let failed = CueListTransfer.Report(of: .failure(CueListCSV.Problem.openQuote(row: 7)), fileName: "a.csv")
        XCTAssertEqual(failed?.title, "“a.csv” Could Not Be Imported")
        XCTAssertEqual(failed?.details, "Row 7: a quotation mark is not closed.")
    }

    // MARK: The library

    func testAnImportedListReplacesNone() {
        let library = CueListLibrary(url: directory.appendingPathComponent("cue-lists.json"))
        for name in ["Night", "night", " Night ", "  "] { library.add(CueList(name: name, source: .generated)) }
        XCTAssertEqual(library.lists.map(\.name), ["List 1", "Night", "night 2", "Night 3", "Imported List"])
        XCTAssertEqual(library.selected.name, "Imported List")
    }
}
