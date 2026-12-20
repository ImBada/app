import XCTest

/// Updates that assemble the new bundle from a slim zip plus separately shipped parts.
/// Fixtures mirror the real layout: a framework with versioned symlinks (like CEF) and a
/// single helper executable (like Deno), each signed ad hoc and sealed into the app.
final class AppUpdaterComponentTests: XCTestCase {
    private let bundleID = "com.bada.VJDeck.updater-test"
    private let frameworkPath = "Contents/Frameworks/Part.framework"
    private let toolPath = "Contents/Helpers/tool"
    private var root: URL!
    private var cache: URL { root.appendingPathComponent("cache") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppUpdater Component Tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        URLProtocol.unregisterClass(PartDownloadStub.self)
        PartDownloadStub.reset()
        try? FileManager.default.removeItem(at: root)
    }

    func testReleaseFindsComponentManifest() throws {
        let json = """
        {"tag_name":"v1.5.5","assets":[
          {"name":"VJDeck-1.5.5.zip","browser_download_url":"https://example.com/full.zip"},
          {"name":"VJDeck-1.5.5-components.json","browser_download_url":"https://example.com/components.json"}]}
        """
        let release = try JSONDecoder().decode(AppUpdater.Release.self, from: Data(json.utf8))
        XCTAssertEqual(release.componentsAsset?.downloadURL.absoluteString, "https://example.com/components.json")
        XCTAssertEqual(release.zipAsset?.downloadURL.absoluteString, "https://example.com/full.zip")
    }

    func testComponentPathsMustStayInsideContents() throws {
        let bundle = URL(fileURLWithPath: "/Applications/VJDeck.app")
        func component(_ path: String) -> ComponentManifest.Component {
            ComponentManifest.Component(name: "Part", path: path, cdhash: "", asset: "", url: nil)
        }
        XCTAssertEqual(try component("Contents/Helpers/deno").location(in: bundle).path,
                       "/Applications/VJDeck.app/Contents/Helpers/deno")
        for path in ["../deno", "Contents/../../deno", "/Contents/Helpers/deno", "Contents", "Contents//deno",
                     "Contents/./deno", "Resources/deno", ""] {
            XCTAssertThrowsError(try component(path).location(in: bundle), path)
        }
    }

    func testPartsDownloadOnlyFromVJDeckOrDenoReleases() {
        for allowed in ["https://github.com/vjdeck/app-components/releases/download/cef-839e1ec49676/CEF.zip",
                        "https://github.com/denoland/deno/releases/download/v2.9.6/deno-aarch64-apple-darwin.zip"] {
            XCTAssertTrue(ComponentManifest.isAllowedDownload(URL(string: allowed)!), allowed)
        }
        for rejected in ["http://github.com/vjdeck/app-components/releases/download/x/CEF.zip",
                         "https://example.com/vjdeck/CEF.zip",
                         "https://github.com.example.com/vjdeck/CEF.zip",
                         "https://user@github.com/vjdeck/CEF.zip",
                         "https://github.com:8443/vjdeck/CEF.zip",
                         "https://github.com/vjdeck/../someone/CEF.zip",
                         "https://github.com/denoland/deno/archive/main.zip",
                         "https://github.com/someone/vjdeck/CEF.zip",
                         "file:///tmp/CEF.zip"] {
            XCTAssertFalse(ComponentManifest.isAllowedDownload(URL(string: rejected)!), rejected)
        }
    }

    func testChangedPartsDownloadFromTheManifestURL() async throws {
        let installed = try makeApp(in: root.appendingPathComponent("Applications"), version: "1.5.4",
                                    toolIdentifier: "older-tool")
        try FileManager.default.removeItem(at: installed.appendingPathComponent(frameworkPath))
        let partURL = "https://github.com/vjdeck/app-components/releases/download/part-1/Part.zip"
        let toolURL = "https://github.com/denoland/deno/releases/download/v2.9.6/deno-aarch64-apple-darwin.zip"
        // Neither part is attached to the app release, and the full zip is missing too.
        let release = try makeRelease(unavailable: ["Part", "tool", "full"], partURLs: ["Part": partURL, "tool": toolURL])

        let pending = try await update(release, installed: installed)

        for path in [frameworkPath, toolPath] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: pending.app.appendingPathComponent(path).path), path)
        }
        XCTAssertEqual(Set(PartDownloadStub.requested.map(\.absoluteString)), [partURL, toolURL])
    }

    func testPartURLElsewhereFallsBackToFullZip() async throws {
        let installed = try makeApp(in: root.appendingPathComponent("Applications"), version: "1.5.4",
                                    toolIdentifier: "older-tool")
        let elsewhere = "https://example.com/vjdeck/deno.zip"
        let release = try makeRelease(unavailable: ["tool"], partURLs: ["tool": elsewhere])

        let pending = try await update(release, installed: installed)

        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.app.appendingPathComponent(toolPath).path))
        XCTAssertFalse(PartDownloadStub.requested.contains(URL(string: elsewhere)!), "never fetched")
    }

    func testIdenticalInstalledPartsAreCopiedWithoutQuarantine() async throws {
        let installed = try makeApp(in: root.appendingPathComponent("Applications"), version: "1.5.4")
        // A DMG install quarantines the framework's symlinks themselves too.
        let quarantined = [toolPath, frameworkPath, frameworkPath + "/Resources",
                           frameworkPath + "/Versions/A/Resources/data.txt"]
        for path in quarantined {
            try run("/usr/bin/xattr", ["-s", "-w", "com.apple.quarantine", "0081;00000000;Safari;",
                                       installed.appendingPathComponent(path).path])
        }
        // Neither the parts nor the full zip can be downloaded, so success means both parts were reused.
        let release = try makeRelease(unavailable: ["Part", "tool", "full"])

        let pending = try await update(release, installed: installed)

        let framework = pending.app.appendingPathComponent(frameworkPath)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: framework.appendingPathComponent("Part").path),
                       "Versions/Current/Part")
        for path in quarantined {
            XCTAssertFalse(try extendedAttributes(of: pending.app.appendingPathComponent(path)).contains("com.apple.quarantine"), path)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: pending.workDirectory.path).sorted(),
                       ["extracted", AppUpdater.ownerFileName])
    }

    func testChangedAndMissingPartsAreDownloaded() async throws {
        let installed = try makeApp(in: root.appendingPathComponent("Applications"), version: "1.5.4",
                                    toolIdentifier: "older-tool")
        try FileManager.default.removeItem(at: installed.appendingPathComponent(frameworkPath))
        let release = try makeRelease(unavailable: ["full"])

        let pending = try await update(release, installed: installed)

        for path in [frameworkPath, toolPath] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: pending.app.appendingPathComponent(path).path), path)
        }
    }

    func testPartModifiedSinceInstallIsDownloadedAgain() async throws {
        let installed = try makeApp(in: root.appendingPathComponent("Applications"), version: "1.5.4")
        let data = installed.appendingPathComponent(frameworkPath).appendingPathComponent("Versions/A/Resources/data.txt")
        try Data("modified".utf8).write(to: data)
        let release = try makeRelease(unavailable: ["tool", "full"])

        let pending = try await update(release, installed: installed)

        let copied = pending.app.appendingPathComponent(frameworkPath).appendingPathComponent("Versions/A/Resources/data.txt")
        XCTAssertEqual(try String(contentsOf: copied, encoding: .utf8), "original")
    }

    func testUnavailablePartFallsBackToFullZip() async throws {
        let installed = try makeApp(in: root.appendingPathComponent("Applications"), version: "1.5.4",
                                    toolIdentifier: "older-tool")
        let release = try makeRelease(unavailable: ["tool"])

        let pending = try await update(release, installed: installed)

        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.app.appendingPathComponent(toolPath).path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path),
                       [pending.workDirectory.lastPathComponent], "the failed attempt's work directory is removed")
    }

    func testPartFromAnotherBuildIsRejected() async throws {
        let installed = try makeApp(in: root.appendingPathComponent("Applications"), version: "1.5.4",
                                    toolIdentifier: "older-tool")
        let other = try makeApp(in: root.appendingPathComponent("Other"), version: "1.5.5", toolIdentifier: "other-tool")
        let release = try makeRelease(unavailable: ["full"], toolZipSource: other.appendingPathComponent(toolPath))

        do {
            _ = try await update(release, installed: installed)
            XCTFail("a part whose hash differs from the manifest must be rejected")
        } catch {
            XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? [], [])
        }
    }

    func testReleaseWithoutManifestUsesFullZip() async throws {
        let installed = try makeApp(in: root.appendingPathComponent("Applications"), version: "1.5.4")
        let release = try makeRelease(unavailable: ["Part", "tool"], includeManifest: false)

        let pending = try await update(release, installed: installed)

        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.app.appendingPathComponent(toolPath).path))
    }

    // MARK: - Helpers

    private func update(_ release: AppUpdater.Release, installed: URL) async throws -> AppUpdater.PendingInstall {
        let full = try XCTUnwrap(release.zipAsset)
        return try await AppUpdater.downloadUpdate(release, fullZip: full, installed: installed,
                                                   bundleIdentifier: bundleID, cache: cache)
    }

    /// Publishes 1.5.5 the way the release script does: full zip, slim zip, one zip per part, and
    /// the manifest. Assets named in `unavailable` ("full" or a part name) point at missing files.
    /// A part named in `partURLs` gets that `url` in the manifest, served by `PartDownloadStub`.
    private func makeRelease(
        unavailable: Set<String> = [],
        includeManifest: Bool = true,
        toolZipSource: URL? = nil,
        partURLs: [String: String] = [:]
    ) throws -> AppUpdater.Release {
        let folder = root.appendingPathComponent("release-\(UUID().uuidString)")
        let app = try makeApp(in: folder.appendingPathComponent("build"), version: "1.5.5")
        var assets: [(name: String, file: URL)] = []
        func add(_ name: String, key: String) -> URL {
            let file = folder.appendingPathComponent(name)
            let published = unavailable.contains(key) ? folder.appendingPathComponent("missing-\(name)") : file
            assets.append((name, published))
            return file
        }

        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, add("VJDeck-1.5.5.zip", key: "full").path])
        let slim = folder.appendingPathComponent("slim/VJDeck.app")
        try run("/usr/bin/ditto", [app.path, slim.path])
        var components: [[String: String]] = []
        for (name, path) in [("Part", frameworkPath), ("tool", toolPath)] {
            let item = app.appendingPathComponent(path)
            let zipped = name == "tool" ? (toolZipSource ?? item) : item
            let asset = "VJDeck-1.5.5-\(name).zip"
            let keepParent = name == "tool" ? [] : ["--keepParent"]
            try run("/usr/bin/ditto", ["-c", "-k", "--norsrc"] + keepParent + [zipped.path, add(asset, key: name).path])
            try FileManager.default.removeItem(at: slim.appendingPathComponent(path))
            var entry = ["name": name, "path": path, "cdhash": try cdhash(of: item), "asset": asset]
            if let url = partURLs[name] {
                entry["url"] = url
                PartDownloadStub.files[URL(string: url)!] = folder.appendingPathComponent(asset)
                URLProtocol.registerClass(PartDownloadStub.self)
            }
            components.append(entry)
        }
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", slim.path, add("VJDeck-1.5.5-slim.zip", key: "slim").path])
        if includeManifest {
            let manifest: [String: Any] = ["format": 1, "slim": "VJDeck-1.5.5-slim.zip", "components": components]
            try JSONSerialization.data(withJSONObject: manifest)
                .write(to: add("VJDeck-1.5.5-components.json", key: "manifest"))
        }

        let release: [String: Any] = [
            "tag_name": "v1.5.5",
            "assets": assets.map { ["name": $0.name, "browser_download_url": $0.file.absoluteString] },
        ]
        return try JSONDecoder().decode(AppUpdater.Release.self, from: JSONSerialization.data(withJSONObject: release))
    }

    /// Ad-hoc signed `VJDeck.app` with a framework and a helper tool sealed as nested code.
    private func makeApp(in directory: URL, version: String, toolIdentifier: String = "tool") throws -> URL {
        let fm = FileManager.default
        let app = directory.appendingPathComponent("VJDeck.app")
        let executable = URL(fileURLWithPath: "/usr/bin/true")
        try fm.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try fm.copyItem(at: executable, to: app.appendingPathComponent("Contents/MacOS/VJDeck"))
        try writePlist([
            "CFBundleIdentifier": bundleID, "CFBundleShortVersionString": version,
            "CFBundleExecutable": "VJDeck", "CFBundlePackageType": "APPL",
        ], to: app.appendingPathComponent("Contents/Info.plist"))

        let framework = app.appendingPathComponent(frameworkPath)
        let versionA = framework.appendingPathComponent("Versions/A")
        try fm.createDirectory(at: versionA.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        try fm.copyItem(at: executable, to: versionA.appendingPathComponent("Part"))
        try Data("original".utf8).write(to: versionA.appendingPathComponent("Resources/data.txt"))
        try writePlist([
            "CFBundleIdentifier": "com.example.Part", "CFBundleExecutable": "Part", "CFBundlePackageType": "FMWK",
        ], to: versionA.appendingPathComponent("Resources/Info.plist"))
        try fm.createSymbolicLink(atPath: framework.appendingPathComponent("Versions/Current").path, withDestinationPath: "A")
        for name in ["Part", "Resources"] {
            try fm.createSymbolicLink(atPath: framework.appendingPathComponent(name).path,
                                      withDestinationPath: "Versions/Current/\(name)")
        }
        try run("/usr/bin/codesign", ["--force", "--sign", "-", framework.path])

        let tool = app.appendingPathComponent(toolPath)
        try fm.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: executable, to: tool)
        try run("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", toolIdentifier, tool.path])

        try run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        return app
    }

    private func writePlist(_ values: [String: Any], to file: URL) throws {
        try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: file)
    }

    /// Read with codesign, as the release script does, rather than with the code under test.
    private func cdhash(of item: URL) throws -> String {
        let output = try run("/usr/bin/codesign", ["-d", "-vvv", item.path])
        let line = try XCTUnwrap(output.split(separator: "\n").first { $0.hasPrefix("CDHash=") })
        return String(line.dropFirst("CDHash=".count))
    }

    /// The item's own attributes; a symlink is not followed.
    private func extendedAttributes(of file: URL) throws -> [String] {
        try run("/usr/bin/xattr", ["-s", file.path]).split(separator: "\n").map(String.init)
    }

    /// Runs a tool, fails the test on a nonzero exit, and returns stdout followed by stderr.
    @discardableResult
    private func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, "\(executable) \(arguments.joined(separator: " ")): \(text)")
        return text
    }
}

/// Serves HTTPS downloads from local files for `URLSession.shared`, and answers 404 to the rest,
/// so no test reaches the network. Records every URL asked for.
private final class PartDownloadStub: URLProtocol {
    nonisolated(unsafe) static var files: [URL: URL] = [:]
    nonisolated(unsafe) static var requested: [URL] = []

    static func reset() {
        files = [:]
        requested = []
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.scheme == "https" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.requested.append(url)
        let data = Self.files[url].flatMap { try? Data(contentsOf: $0) }
        let response = HTTPURLResponse(url: url, statusCode: data == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
