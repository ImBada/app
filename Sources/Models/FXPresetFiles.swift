import Foundation
import UniformTypeIdentifiers

/// A preset as a file of its own, to move between Macs, back up or share:
/// the same JSON as a file in `Effect Presets/`, with its own extension.
enum FXPresetFile {
    static let pathExtension = "vjdeckfx"
    static let type = UTType(exportedAs: "com.bada.vjdeck.effect-preset", conformingTo: .json)
    /// Larger files are not presets; reading one would only stall the queue.
    static let maximumSize = 16 << 20

    /// Import and a drop take exported files and the library's own `.json` files.
    static func isImportable(_ url: URL) -> Bool {
        url.isFileURL && [pathExtension, "json"].contains(url.pathExtension.lowercased())
    }

    enum Problem: Error, Equatable {
        /// Not JSON, or a file that could not be read.
        case unreadable
        /// JSON, but without a chain this build can read.
        case notAPreset
        /// From a later build: a larger `formatVersion` for the preset or its chain.
        case newer
    }

    /// A preset file as read, before it joins the library.
    struct Contents {
        /// Nil when the file has none or it is not a UUID.
        let id: UUID?
        /// Trimmed and never empty: the file's name when the record has none.
        let name: String
        let chain: FXChain
        /// The whole record, so importing keeps what this build does not understand.
        let record: [String: Any]
        /// Effect records this build cannot use: kinds it lacks, which the
        /// chain keeps, and records it cannot read at all.
        let unusableEffects: Int
    }

    static func read(_ data: Data, fileName: String) throws -> Contents {
        guard let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Problem.unreadable
        }
        let chainRecord = record["chain"] as? [String: Any]
        let version = record["formatVersion"] as? Int ?? 0
        let chainVersion = chainRecord?["formatVersion"] as? Int ?? 0
        if version > FXPreset.formatVersion || chainVersion > FXChain.formatVersion { throw Problem.newer }
        guard let chainRecord,
              let chainData = try? JSONSerialization.data(withJSONObject: chainRecord),
              let chain = try? JSONDecoder().decode(FXChain.self, from: chainData) else {
            throw Problem.notAPreset
        }
        let stored = (record["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stem = (fileName as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        let records = (chainRecord["effects"] as? [Any])?.count ?? 0
        return Contents(
            id: (record["id"] as? String).flatMap(UUID.init(uuidString:)),
            name: !stored.isEmpty ? stored : !stem.isEmpty ? stem : "Imported Preset",
            chain: chain,
            record: record,
            unusableEffects: max(0, records - chain.effects.count)
        )
    }

    /// Only a regular file, after links, of a known size: reading a pipe would block the queue.
    static func read(contentsOf url: URL) throws -> Contents {
        let resolved = url.resolvingSymlinksInPath()
        let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values?.isRegularFile == true, let size = values?.fileSize, size <= maximumSize,
              let data = try? Data(contentsOf: resolved) else { throw Problem.unreadable }
        return try read(data, fileName: url.lastPathComponent)
    }

    /// A file name for the preset, or for something else with a name: its name without the characters Finder
    /// cannot keep or that would hide the file.
    static func fileName(for name: String, fallback: String = "Preset", pathExtension: String = pathExtension) -> String {
        var base = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasPrefix(".") { base = base.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines) }
        return (base.isEmpty ? fallback : base) + "." + pathExtension
    }
}

/// Moves presets between files and the library. Files are read and written on
/// `FXStorage.queue`; the library changes on the main thread.
@MainActor
enum FXPresetTransfer {
    struct ImportReport {
        struct Imported {
            let preset: FXPreset
            /// The name in the file, when another preset had it.
            let renamedFrom: String?
        }

        var imported: [Imported] = []
        /// Presets already in the library: the same ID, name and effects.
        var alreadyPresent: [String] = []
        /// Imported or already present presets with effects this build cannot use.
        var unusableEffects: [(name: String, count: Int)] = []
        var failures: [(fileName: String, problem: FXPresetFile.Problem)] = []

        /// Lines past this many are counted, not listed.
        static let maximumDetails = 10

        var title: String {
            switch imported.count {
            case 0: return failures.isEmpty ? "Already Imported" : "No Presets Imported"
            case 1 where failures.isEmpty: return "Imported “\(imported[0].preset.name)”"
            default:
                let total = imported.count + alreadyPresent.count + failures.count
                return failures.isEmpty ? "Imported \(imported.count) Presets" : "Imported \(imported.count) of \(total) Presets"
            }
        }

        var details: String {
            var lines: [String] = []
            for item in imported {
                guard let original = item.renamedFrom else { continue }
                lines.append("“\(original)” was imported as “\(item.preset.name)”: a preset with that name already exists.")
            }
            for name in alreadyPresent {
                lines.append("“\(name)” is already in your presets.")
            }
            for (name, count) in unusableEffects {
                lines.append(count == 1
                    ? "“\(name)” has 1 effect this version of VJDeck cannot use."
                    : "“\(name)” has \(count) effects this version of VJDeck cannot use.")
            }
            for (fileName, problem) in failures {
                switch problem {
                case .unreadable: lines.append("“\(fileName)” could not be read.")
                case .notAPreset: lines.append("“\(fileName)” is not an effect preset.")
                case .newer: lines.append("“\(fileName)” was made by a newer version of VJDeck.")
                }
            }
            guard lines.count > Self.maximumDetails else { return lines.joined(separator: "\n") }
            let hidden = lines.count - Self.maximumDetails + 1
            return (lines.prefix(Self.maximumDetails - 1) + ["And \(hidden) more."]).joined(separator: "\n")
        }
    }

    /// Reads every file, then adds each readable one. One bad file stops none of the others.
    static func importFiles(_ urls: [URL], into library: FXPresetLibrary,
                            completion: @escaping @MainActor (ImportReport) -> Void) {
        // Used only back on the main thread.
        nonisolated(unsafe) let library = library
        FXStorage.queue.async {
            let results = urls.map { url in
                (url.lastPathComponent, Result { try FXPresetFile.read(contentsOf: url) })
            }
            DispatchQueue.main.async {
                var report = ImportReport()
                for (fileName, result) in results {
                    switch result {
                    case .failure(let error):
                        report.failures.append((fileName, error as? FXPresetFile.Problem ?? .unreadable))
                    case .success(let contents):
                        let name: String
                        switch library.add(contents) {
                        case .added(let preset):
                            report.imported.append(.init(
                                preset: preset,
                                renamedFrom: FXPreset.key(for: preset.name) == FXPreset.key(for: contents.name)
                                    ? nil : contents.name
                            ))
                            name = preset.name
                        case .alreadyPresent(let preset):
                            report.alreadyPresent.append(preset.name)
                            name = preset.name
                        }
                        if contents.unusableEffects > 0 { report.unusableEffects.append((name, contents.unusableEffects)) }
                    }
                }
                completion(report)
            }
        }
    }

    /// Writes one preset to `url`. The error is nil when it was written.
    static func export(_ id: UUID, from library: FXPresetLibrary, to url: URL,
                       completion: @escaping @MainActor (Error?) -> Void) {
        guard let data = library.fileData(for: id) else { return completion(CocoaError(.fileNoSuchFile)) }
        FXStorage.queue.async {
            let result = Result { try data.write(to: url, options: .atomic) }
            DispatchQueue.main.async {
                if case .failure(let error) = result { completion(error) } else { completion(nil) }
            }
        }
    }

    /// Writes every preset to `directory`, a file each, named by the preset.
    /// A name a file there already has gets a number, so no file is replaced.
    /// Completes with the names of the presets that could not be written.
    static func exportAll(from library: FXPresetLibrary, to directory: URL,
                          completion: @escaping @MainActor ([String]) -> Void) {
        let files = library.presets.compactMap { preset in library.fileData(for: preset.id).map { (preset.name, $0) } }
        FXStorage.queue.async {
            var failed: [String] = []
            var taken = Set<String>()
            for (name, data) in files {
                let url = uniqueURL(for: FXPresetFile.fileName(for: name), in: directory, taken: &taken)
                do { try data.write(to: url, options: .withoutOverwriting) } catch { failed.append(name) }
            }
            DispatchQueue.main.async { completion(failed) }
        }
    }

    /// "Wash.vjdeckfx", or "Wash 2.vjdeckfx" and so on when a file or an earlier
    /// export in the same batch has it. Names compare without case, as on APFS.
    nonisolated static func uniqueURL(for fileName: String, in directory: URL, taken: inout Set<String>) -> URL {
        let base = (fileName as NSString).deletingPathExtension
        let pathExtension = (fileName as NSString).pathExtension
        var number = 1
        while true {
            let name = number == 1 ? fileName : "\(base) \(number).\(pathExtension)"
            let url = directory.appendingPathComponent(name)
            if !taken.contains(name.lowercased()), !FileManager.default.fileExists(atPath: url.path) {
                taken.insert(name.lowercased())
                return url
            }
            number += 1
        }
    }
}
