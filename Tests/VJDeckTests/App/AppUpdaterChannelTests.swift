import XCTest

@MainActor
final class AppUpdaterChannelTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var root: URL!

    override func setUp() async throws {
        suite = "AppUpdaterChannelTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Versions and releases

    func testBetaComesBeforeItsStableVersion() {
        let ascending = ["1.10.3", "1.11.0-b4", "1.11.0-b4-rc", "1.11.0-b10", "1.11.0", "1.11.1-b1", "1.11.1"]
        for (index, version) in ascending.enumerated() {
            for (other, older) in ascending.enumerated() {
                XCTAssertEqual(AppUpdater.isVersion(version, newerThan: older), index > other, "\(version) > \(older)")
            }
        }
        XCTAssertFalse(AppUpdater.isVersion("1.11-b4", newerThan: "1.11.0-b4"))
        XCTAssertTrue(AppUpdater.isStableVersion("1.11.0"))
        XCTAssertFalse(AppUpdater.isStableVersion("1.11.0-b4"))
    }

    func testStableIgnoresBetasEvenWithoutThePrereleaseMark() throws {
        let releases = [try release("1.12.0-b1", prerelease: false), try release("1.12.0", prerelease: true),
                        try release("1.13.0", draft: true), try release("1.11.0")]
        XCTAssertEqual(AppUpdater.newestRelease(in: releases, on: .stable)?.version, "1.11.0")
        XCTAssertNil(AppUpdater.newestRelease(in: Array(releases.prefix(3)), on: .stable))
    }

    func testBetaTakesTheHighestVersionWhateverTheOrder() throws {
        // 1.10.4 came out last, as a fix for the current stable version.
        let releases = [try release("1.10.4"), try release("1.11.0-b9", prerelease: true),
                        try release("1.11.0-b10", prerelease: true), try release("1.10.3"),
                        try release("1.12.0-b1", prerelease: true, draft: true), try release("nightly", prerelease: true)]
        XCTAssertEqual(AppUpdater.newestRelease(in: releases, on: .beta)?.version, "1.11.0-b10")
        XCTAssertEqual(AppUpdater.newestRelease(in: releases + [try release("1.11.0")], on: .beta)?.version, "1.11.0")
    }

    func testBetaWithoutAnAppForThisMacIsSkipped() throws {
        let releases = [try release("1.11.0-b5", prerelease: true, zip: false), try release("1.11.0-b4", prerelease: true)]
        XCTAssertEqual(AppUpdater.newestRelease(in: releases, on: .beta)?.version, "1.11.0-b4")
    }

    // MARK: - Settings

    func testDefaultsAreAutomaticAndStable() {
        let updater = makeUpdater(version: "1.10.3")
        XCTAssertTrue(updater.updatesAutomatically)
        XCTAssertEqual(updater.channel, .stable)
        XCTAssertFalse(updater.isBetaBuild)
    }

    func testSettingsAreRemembered() {
        let updater = makeUpdater(version: "1.10.3")
        updater.setUpdatesAutomatically(false)
        updater.setChannel(.beta)
        let next = makeUpdater(version: "1.10.3")
        XCTAssertFalse(next.updatesAutomatically)
        XCTAssertEqual(next.channel, .beta)
    }

    func testBetaBuildForcesBetaUntilTheUserSwitchesBackOnAStableBuild() {
        makeUpdater(version: "1.10.3").setChannel(.beta)
        makeUpdater(version: "1.10.3").setChannel(.stable)
        XCTAssertEqual(makeUpdater(version: "1.10.3").channel, .stable)

        let beta = makeUpdater(version: "1.11.0-b5")
        XCTAssertTrue(beta.isBetaBuild)
        XCTAssertEqual(beta.channel, .beta)
        beta.setChannel(.stable)
        XCTAssertEqual(beta.channel, .beta)

        let stable = makeUpdater(version: "1.11.0")
        XCTAssertEqual(stable.channel, .beta, "the stable version that follows a beta must not switch by itself")
        stable.setChannel(.stable)
        XCTAssertEqual(makeUpdater(version: "1.11.0").channel, .stable)
    }

    func testBetaOpenedWithoutInstallingLeavesTheInstalledCopyOnStable() {
        let beta = makeUpdater(version: "1.12.0-b1", isInstalled: false)
        XCTAssertEqual(beta.channel, .beta)
        beta.setChannel(.stable)
        XCTAssertEqual(beta.channel, .beta)
        XCTAssertEqual(makeUpdater(version: "1.11.0").channel, .stable)
    }

    // MARK: - Checks

    func testVersionThatFailedToInstallIsNotDownloadedAgain() async throws {
        let found = try release("1.11.0")
        let updater = makeUpdater(version: "1.10.3", failedVersion: "1.11.0", latest: { _ in found })
        updater.checkOnLaunch()
        await waitUntil { updater.updateMessage != nil }
        XCTAssertEqual(updater.availableVersion, "1.11.0")
        XCTAssertNil(updater.pending)
        XCTAssertEqual(madeDownloads, 0)
    }

    func testBetaBuildDownloadsTheNextBeta() async throws {
        let found = try release("1.11.0-b6", prerelease: true)
        var channels: [UpdateChannel] = []
        let updater = makeUpdater(version: "1.11.0-b5", latest: { channels.append($0); return found })
        updater.checkOnLaunch()
        await waitUntil { updater.readyVersion == "1.11.0-b6" }
        XCTAssertEqual(channels, [.beta])
        XCTAssertFalse(updater.isDownloading)
    }

    func testOffOffersAManualDownloadOnly() async throws {
        let found = try release("1.11.0")
        defaults.set(false, forKey: AppUpdater.updatesAutomaticallyKey)
        var downloads = 0
        let updater = makeUpdater(version: "1.10.3", latest: { _ in found }, onDownload: { downloads += 1 })
        updater.checkOnLaunch()
        await waitUntil { updater.updateMessage != nil }
        XCTAssertEqual(updater.availableVersion, "1.11.0")
        XCTAssertNil(updater.readyVersion)
        XCTAssertEqual(downloads, 0)

        updater.setUpdatesAutomatically(true)
        await waitUntil { updater.readyVersion == "1.11.0" }
        XCTAssertEqual(downloads, 1)
    }

    func testTurningOffDropsAFinishedDownload() async throws {
        let found = try release("1.11.0")
        let updater = makeUpdater(version: "1.10.3", latest: { _ in found })
        updater.checkOnLaunch()
        await waitUntil { updater.pending != nil }
        let work = try XCTUnwrap(updater.pending?.workDirectory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.path))

        updater.setUpdatesAutomatically(false)
        XCTAssertNil(updater.pending, "quitting now must not install it")
        await waitUntil { updater.updateMessage != nil && !FileManager.default.fileExists(atPath: work.path) }
        XCTAssertNil(updater.pending)
        XCTAssertEqual(updater.availableVersion, "1.11.0")
    }

    func testChannelChangeDropsADownloadStillRunning() async throws {
        let beta = try release("1.11.0-b5", prerelease: true)
        var finishDownload: CheckedContinuation<Void, Never>?
        let updater = makeUpdater(
            version: "1.10.3",
            latest: { $0 == .beta ? beta : nil },
            onDownload: { await withCheckedContinuation { finishDownload = $0 } }
        )
        updater.setChannel(.beta)
        await waitUntil { finishDownload != nil }
        XCTAssertTrue(updater.isDownloading)

        updater.setChannel(.stable)
        XCTAssertFalse(updater.isDownloading)
        XCTAssertNil(updater.availableVersion)
        finishDownload?.resume()
        // The late download is removed instead of becoming the pending update.
        await waitUntil { self.workDirectories().count == 0 && self.madeDownloads == 1 }
        XCTAssertNil(updater.pending)
        XCTAssertNil(updater.updateMessage)
    }

    // MARK: - Helpers

    private var madeDownloads = 0

    private func makeUpdater(
        version: String,
        isInstalled: Bool = true,
        failedVersion: String? = nil,
        latest: @escaping (UpdateChannel) async throws -> AppUpdater.Release? = { _ in nil },
        onDownload: @escaping @MainActor () async -> Void = {}
    ) -> AppUpdater {
        AppUpdater(defaults: defaults, currentVersion: version, isInstalled: isInstalled, steps: AppUpdater.Steps(
            isEnabled: { true },
            latestRelease: latest,
            canReplaceInstalledApp: { true },
            failedVersion: { failedVersion },
            download: { @MainActor release, _ in
                await onDownload()
                let work = self.root.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                self.madeDownloads += 1
                return AppUpdater.PendingInstall(
                    version: release.version, app: work.appendingPathComponent("VJDeck.app"), workDirectory: work)
            }
        ))
    }

    private func workDirectories() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
    }

    private func release(_ version: String, prerelease: Bool = false, draft: Bool = false, zip: Bool = true) throws -> AppUpdater.Release {
        let assets = zip
            ? #"{"name":"VJDeck-\#(version)\#(AppUpdater.zipSuffix).zip","browser_download_url":"https://example.com/VJDeck.zip"}"# : ""
        let json = #"{"tag_name":"v\#(version)","prerelease":\#(prerelease),"draft":\#(draft),"assets":[\#(assets)]}"#
        return try JSONDecoder().decode(AppUpdater.Release.self, from: Data(json.utf8))
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition(), file: file, line: line)
    }
}
