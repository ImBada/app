import Foundation

/// A list's cues as a CSV file, to work on in a spreadsheet: a row each, worded much as in the
/// window. Files are out there with these words: when one changes, the old one must still be read.
enum CueListCSV {
    static let pathExtension = "csv"
    /// Larger files are no cue lists.
    static let maximumSize = 4 << 20

    enum Column: String, CaseIterable {
        case enabled = "Enabled", time = "Time", fps = "FPS", target = "Target", action = "Action", value = "Value", name = "Name"

        static let required: [Column] = [.time, .target, .action]
    }

    enum Problem: Error, Equatable {
        /// Not text, too large, or a file that could not be read.
        case unreadable
        /// The first row names no Time, Target and Action columns.
        case noHeader
        /// A quotation mark in this row is never closed, so what follows it cannot be told apart.
        case openQuote(row: Int)

        var message: String {
            switch self {
            case .unreadable: return "The file could not be read."
            case .noHeader: return "The first row must name the columns, with at least Time, Target and Action."
            case .openQuote(let row): return "Row \(row): a quotation mark is not closed."
            }
        }
    }

    /// Something to say about a row, numbered as a spreadsheet does.
    struct Note: Equatable, Sendable {
        let row: Int
        let text: String
    }

    struct Contents: Sendable {
        var cues: [Cue] = []
        /// Rows that are no cue, and why.
        var skipped: [Note] = []
        /// What cues refer to that is not there. They keep it, and say so in the window too.
        var missing: [Note] = []
    }

    private struct RowError: Error {
        let text: String
        init(_ text: String) { self.text = text }
    }

    // MARK: - Writing

    /// The cues in the order they run. `presets`: the names presets have now. Looks where the
    /// cues' files are: not for the main thread.
    static func data(for list: CueList, rate: TimecodeRate, presets: [CuePreset]) -> Data {
        let presetNames = Dictionary(presets.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var paths: [CueFile: String] = [:]
        func path(of file: CueFile) -> String {
            if let path = paths[file] { return path }
            // Paths come from the disk with Hangul and accents taken apart, which a spreadsheet's
            // search does not find and other encodings cannot hold. Only those are put together:
            // the rest would change some single characters (李) that ExFAT and HFS+ tell apart.
            let path = file.lastKnownPath.map {
                $0.unicodeScalars.count > 1 ? String($0).precomposedStringWithCanonicalMapping : String($0)
            }.joined()
            paths[file] = path
            return path
        }
        func value(of cue: Cue) -> String {
            if cue.switchesEffects { return cue.effect?.title ?? (cue.kind == .off ? allEffects : "") }
            switch cue.kind {
            case .play, .load: return cue.file.map(path) ?? ""
            case .hotCue: return "\(cue.hotCue)"
            case .fadeToA, .fadeToB: return text(for: cue.length)
            case .opacity: return text(forOpacity: cue.opacity)
            case .preset: return cue.preset.map { presetNames[$0.id] ?? $0.name } ?? ""
            case .pause, .cue, .stop, .on, .off, .show, .hide: return ""
            }
        }
        var rows = [Column.allCases.map(\.rawValue)]
        for cue in list.ordered.map(\.cue) {
            let rate = exactRate(for: cue.time, preferred: rate)
            rows.append(Column.allCases.map { column in
                switch column {
                case .enabled: return cue.isOn ? "Yes" : "No"
                case .time: return Timecode(seconds: cue.time, rate: rate).text
                case .fps: return "\(rate.rawValue)"
                case .target: return cue.target.title
                case .action: return text(for: cue.kind)
                case .value: return value(of: cue)
                case .name: return cue.name
                }
            })
        }
        let lines = rows.map { $0.map(quoted).joined(separator: ",") + "\r\n" }.joined()
        // Without the mark, Excel takes the file for the Mac's old encoding.
        return Data("\u{FEFF}".utf8) + Data(lines.utf8)
    }

    /// The rate the time is a frame of: a cue keeps its time when the timecode's rate changes.
    private static func exactRate(for time: Double, preferred: TimecodeRate) -> TimecodeRate {
        ([preferred] + TimecodeRate.allCases).first { Timecode(seconds: time, rate: $0).seconds == time } ?? preferred
    }

    private static func quoted(_ field: String) -> String {
        let special: Set<Unicode.Scalar> = [",", ";", "\t", "\"", "\r", "\n"]
        guard field.unicodeScalars.contains(where: special.contains)
            || field.first?.isWhitespace == true || field.last?.isWhitespace == true else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    // MARK: - Reading

    /// Only a regular file, after links, of a known size: reading a pipe would never end.
    static func read(contentsOf url: URL, rate: TimecodeRate, presets: [CuePreset]) throws -> Contents {
        let resolved = url.resolvingSymlinksInPath()
        let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values?.isRegularFile == true, let size = values?.fileSize, size <= maximumSize,
              let data = try? Data(contentsOf: resolved) else { throw Problem.unreadable }
        return try read(data, rate: rate, presets: presets, directory: url.deletingLastPathComponent())
    }

    /// `rate`: for rows without an FPS of their own. `directory`: where paths that do not begin
    /// with "/" start. Looks for the cues' files: not for the main thread.
    static func read(_ data: Data, rate: TimecodeRate, presets: [CuePreset], directory: URL) throws -> Contents {
        guard let text = text(from: data) else { throw Problem.unreadable }
        let rows = try rows(in: text, separator: separator(in: text))
        guard let headerIndex = rows.firstIndex(where: { !isBlank($0) }),
              let columns = columns(in: rows[headerIndex]) else { throw Problem.noHeader }
        var reader = RowReader(rate: rate, presets: presets, directory: directory)
        var contents = Contents()
        for (index, row) in rows.enumerated().dropFirst(headerIndex + 1) where !isBlank(row) {
            let number = index + 1
            do {
                let (cue, missing) = try reader.cue { column in
                    columns[column].flatMap { row.indices.contains($0) ? row[$0] : nil } ?? ""
                }
                contents.cues.append(cue)
                if let missing { contents.missing.append(Note(row: number, text: missing)) }
            } catch {
                contents.skipped.append(Note(row: number, text: (error as? RowError)?.text ?? "\(error)"))
            }
        }
        return contents
    }

    /// UTF-8, UTF-16 with its mark, or what a Korean Excel's plain "CSV" is in.
    private static func text(from data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return String(data: data, encoding: .utf16) }
        let data = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data
        let korean = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosKorean.rawValue))
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: String.Encoding(rawValue: korean))
    }

    /// A comma, or what a spreadsheet writes instead where the comma is the decimal point.
    private static func separator(in text: String) -> Unicode.Scalar {
        let lines = text.unicodeScalars.split { $0 == "\r" || $0 == "\n" }
        guard let header = lines.first(where: { $0.contains { CharacterSet.alphanumerics.contains($0) } }) else { return "," }
        return [",", ";", "\t"].first { separator in
            (try? rows(in: String(header), separator: separator))?.first.flatMap(columns) != nil
        } ?? ","
    }

    private static func columns(in header: [String]) -> [Column: Int]? {
        var columns: [Column: Int] = [:]
        for (index, title) in header.enumerated() {
            if let column = Column.allCases.first(where: { key($0.rawValue) == key(title) }), columns[column] == nil {
                columns[column] = index
            }
        }
        return Column.required.allSatisfy { columns[$0] != nil } ? columns : nil
    }

    private static func isBlank(_ row: [String]) -> Bool {
        row.allSatisfy { $0.allSatisfy(\.isWhitespace) }
    }

    /// The fields of every line, blank ones too. By scalars: "\r\n" is a single `Character`.
    private static func rows(in text: String, separator: Unicode.Scalar) throws -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = String.UnicodeScalarView()
        var isInQuotes = false
        var hadQuotes = false
        func endField() {
            row.append(String(field))
            field = String.UnicodeScalarView()
            hadQuotes = false
        }
        func endRow() {
            endField()
            rows.append(row)
            row = []
        }
        var rest = text.unicodeScalars.makeIterator()
        var next = rest.next()
        while let scalar = next {
            next = rest.next()
            if isInQuotes {
                if scalar != "\"" {
                    field.append(scalar)
                } else if next == "\"" {
                    field.append(scalar)
                    next = rest.next()
                } else {
                    isInQuotes = false
                }
                continue
            }
            switch scalar {
            case "\"" where field.isEmpty && !hadQuotes:
                isInQuotes = true
                hadQuotes = true
            case separator: endField()
            case "\r" where next == "\n": break
            case "\r", "\n": endRow()
            default: field.append(scalar)
            }
        }
        guard !isInQuotes else { throw Problem.openQuote(row: rows.count + 1) }
        if !row.isEmpty || !field.isEmpty || hadQuotes { endRow() }
        return rows
    }

    /// How words are compared: without case, width or spaces.
    private static func key(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil).filter { !$0.isWhitespace }
    }

    private static func isEmpty(_ field: String) -> Bool { field.allSatisfy(\.isWhitespace) }

    // MARK: - A row

    private struct RowReader {
        let rate: TimecodeRate
        let presets: [CuePreset]
        let directory: URL
        /// Those found before: a list opens the same file many times.
        private var files: [URL: (file: CueFile, isThere: Bool)] = [:]

        init(rate: TimecodeRate, presets: [CuePreset], directory: URL) {
            self.rate = rate
            self.presets = presets
            self.directory = directory
        }

        /// The cue, and what it refers to that is not there.
        mutating func cue(_ field: (Column) -> String) throws -> (Cue, missing: String?) {
            func trimmed(_ column: Column) -> String { field(column).trimmingCharacters(in: .whitespacesAndNewlines) }
            let time = try seconds(trimmed(.time), fps: trimmed(.fps))
            let targetText = trimmed(.target)
            guard let target = CueTarget.all.first(where: { [key($0.title), $0.path].contains(key(targetText)) }) else {
                throw RowError(targetText.isEmpty ? "no Target" : "“\(targetText)” is not a target")
            }
            let actionText = trimmed(.action)
            guard let kind = target.kinds.first(where: { words(for: $0).contains(key(actionText)) }) else {
                throw RowError(actionText.isEmpty ? "no Action"
                    : "“\(actionText)” is not an action of \(target.title) (\(target.kinds.map(text).joined(separator: ", ")))")
            }
            var cue = Cue(time: time, target: target, kind: kind)
            cue.isOn = try isOn(trimmed(.enabled))
            cue.name = field(.name)
            let missing = try setValue(field(.value), of: &cue)
            return (cue, missing)
        }

        private func seconds(_ text: String, fps: String) throws -> Double {
            var rate = rate
            if !fps.isEmpty {
                guard let own = Int(fps).flatMap(TimecodeRate.init) else {
                    throw RowError("“\(fps)” is not one of the timecode's frame rates")
                }
                rate = own
            }
            guard !text.isEmpty else { throw RowError("no Time") }
            // In full: "1:30" could be a minute and a half or a second and a half.
            guard text.split(omittingEmptySubsequences: false, whereSeparator: { !$0.isNumber }).count == 4,
                  let timecode = Timecode(text: text, rate: rate) else {
                throw RowError("“\(text)” is not a time (HH:MM:SS:FF) at \(rate.rawValue) fps")
            }
            return timecode.seconds
        }

        private func isOn(_ text: String) throws -> Bool {
            switch key(text) {
            case "", "yes", "on", "true", "1": return true
            case "no", "off", "false", "0": return false
            default: throw RowError("Enabled is “\(text)”, not Yes or No")
            }
        }

        /// Returns what the cue refers to that is not there.
        private mutating func setValue(_ field: String, of cue: inout Cue) throws -> String? {
            let text = field.trimmingCharacters(in: .whitespacesAndNewlines)
            if cue.switchesEffects {
                guard !text.isEmpty, !(cue.kind == .off && key(text) == key(allEffects)) else { return nil }
                guard let effect = effect(key(text)) else { throw RowError("“\(text)” is not an effect") }
                cue.effect = effect
                return nil
            }
            switch cue.kind {
            case .play, .load:
                guard !text.isEmpty else { return nil }
                // First as it is: a file's name can end in a space.
                var (file, isThere) = try file(field)
                if !isThere, text != field { (file, isThere) = try self.file(text) }
                cue.file = file
                return isThere ? nil : "“\(text)” was not found"
            case .hotCue:
                guard let slot = Int(text), (1...HotCueSlots.count).contains(slot) else {
                    throw RowError(text.isEmpty ? "no hot cue number" : "“\(text)” is not a hot cue (1–\(HotCueSlots.count))")
                }
                cue.hotCue = slot
            case .fadeToA, .fadeToB:
                guard let length = length(key(text)) else {
                    throw RowError("“\(text)” is not a length, such as Instant, 2 s or 4 beats")
                }
                cue.length = length
            case .opacity:
                // Not without the sign: 1 could be 1% or all of it.
                guard text.hasSuffix("%"), let percent = Float(text.dropLast().trimmingCharacters(in: .whitespaces)),
                      (0...100).contains(percent) else {
                    throw RowError(text.isEmpty ? "no opacity" : "“\(text)” is not an opacity (0%–100%)")
                }
                cue.opacity = percent / 100
            case .preset:
                guard !text.isEmpty else { return nil }
                if let preset = presets.first(where: { FXPreset.key(for: $0.name) == FXPreset.key(for: text) }) {
                    cue.preset = preset
                } else if key(text) != "none" {
                    cue.preset = CuePreset(id: UUID(), name: text)
                    return "there is no preset “\(text)”"
                }
            case .pause, .cue, .stop, .on, .off, .show, .hide: break
            }
            return nil
        }

        private mutating func file(_ text: String) throws -> (CueFile, isThere: Bool) {
            let url: URL
            if text.hasPrefix("file://"), let link = URL(string: text) {
                url = link.standardizedFileURL
            } else if text.hasPrefix("~/") {
                url = URL(fileURLWithPath: NSString(string: text).expandingTildeInPath).standardizedFileURL
            } else {
                url = URL(fileURLWithPath: text, relativeTo: directory).absoluteURL.standardizedFileURL
            }
            if let known = files[url] { return known }
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory != true else {
                throw RowError("“\(text)” is a folder")
            }
            let found = try? CueFile(url: url)
            files[url] = (found ?? CueFile(missing: url), found != nil)
            return (found ?? CueFile(missing: url), found != nil)
        }
    }

    // MARK: - Words

    private static let allEffects = "All effects"

    /// The arrows of → A and → B cannot be typed, and are lost in some encodings.
    private static func text(for kind: Cue.Kind) -> String {
        switch kind {
        case .fadeToA: return "Fade to A"
        case .fadeToB: return "Fade to B"
        default: return kind.title
        }
    }

    private static func words(for kind: Cue.Kind) -> [String] { [text(for: kind), kind.title, kind.rawValue].map(key) }

    private static func text(for length: CueLength) -> String {
        guard case .seconds(let seconds) = length else { return length.title }
        return (seconds.rounded() == seconds && seconds < 1e6 ? "\(Int(seconds))" : "\(seconds)") + " s"
    }

    private static func length(_ key: String) -> CueLength? {
        if key.isEmpty || key == "instant" { return .instant }
        let digits = key.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }
        switch key.dropFirst(digits.count) {
        case "s", "sec", "second", "seconds":
            guard let seconds = Double(digits), seconds <= 3600 else { return nil }
            return seconds > 0 ? .seconds(seconds) : .instant
        case "beat", "beats":
            guard let beats = Int(digits), beats <= 9999 else { return nil }
            return beats > 0 ? .beats(beats) : .instant
        default: return nil
        }
    }

    private static func text(forOpacity opacity: Float) -> String {
        let percent = (opacity * 100).rounded()
        return (percent / 100 == opacity ? "\(Int(percent))" : "\(opacity * 100)") + "%"
    }

    /// "blur" and "blur2" from "Blur" and "Blur 2". No effect's own name ends in a number.
    private static func effect(_ key: String) -> CueEffect? {
        func kindID(_ name: some StringProtocol) -> String? {
            FXDefinition.all.first { [self.key($0.displayName), $0.id].contains(String(name)) }?.id
        }
        if let kindID = kindID(key) { return CueEffect(kindID: kindID, number: 1) }
        guard let last = key.lastIndex(where: { !($0.isASCII && $0.isNumber) }),
              case let digits = key[key.index(after: last)...], let number = Int(digits), number > 0,
              let kindID = kindID(key[...last]) else { return nil }
        return CueEffect(kindID: kindID, number: number)
    }
}

/// Moves cue lists between CSV files and the app, reading and writing off the main thread.
@MainActor
enum CueListTransfer {
    private nonisolated static let queue = DispatchQueue(label: "com.bada.VJDeck.cue-list-files", qos: .userInitiated)

    /// The error is nil when it was written.
    static func export(_ list: CueList, rate: TimecodeRate, presets: [CuePreset], to url: URL,
                       completion: @escaping @MainActor (Error?) -> Void) {
        queue.async {
            let result = Result { try CueListCSV.data(for: list, rate: rate, presets: presets).write(to: url, options: .atomic) }
            DispatchQueue.main.async {
                if case .failure(let error) = result { completion(error) } else { completion(nil) }
            }
        }
    }

    static func read(_ url: URL, rate: TimecodeRate, presets: [CuePreset],
                     completion: @escaping @MainActor (Result<CueListCSV.Contents, Error>) -> Void) {
        queue.async {
            let result = Result { try CueListCSV.read(contentsOf: url, rate: rate, presets: presets) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// What to say after an import.
    struct Report: Equatable {
        let title: String
        let details: String
        /// Lines past this many are counted, not listed.
        static let maximumDetails = 10

        /// Nil when every row became a cue and nothing is missing.
        init?(of result: Result<CueListCSV.Contents, Error>, fileName: String) {
            switch result {
            case .failure(let error):
                title = "“\(fileName)” Could Not Be Imported"
                details = (error as? CueListCSV.Problem ?? .unreadable).message
            case .success(let contents):
                let notes = contents.skipped.map { "Row \($0.row) was left out: \($0.text)." }
                    + contents.missing.map { "Row \($0.row): \($0.text). The cue is kept." }
                guard !notes.isEmpty else { return nil }
                let total = contents.cues.count + contents.skipped.count
                title = contents.cues.isEmpty ? "No Cues Imported"
                    : "Imported " + (contents.skipped.isEmpty ? "" : "\(contents.cues.count) of ") + (total == 1 ? "1 Cue" : "\(total) Cues")
                let hidden = notes.count > Self.maximumDetails ? notes.count - Self.maximumDetails + 1 : 0
                details = (notes.dropLast(hidden) + (hidden > 0 ? ["And \(hidden) more."] : [])).joined(separator: "\n")
            }
        }
    }
}
