import AppKit
import Darwin
import Foundation

/// Downloads updates quietly at launch and installs them after the app exits.
/// Copies outside Applications and failed installs retain a manual download link.
@MainActor
final class AppUpdater: ObservableObject {
    static let shared = AppUpdater()
    /// Releases are published here. Copies up to 1.8.0 check `vjdeck/site`, whose last release (v1.9.0) moves them here.
    nonisolated static let repository = "vjdeck/app"
    /// Release asset name prefix and bundle name inside the zip (`VJDeck-<version>.zip` → `VJDeck.app`).
    nonisolated static let appName = "VJDeck"
    /// The Intel build has its own full zip (`VJDeck-<version>-x86_64.zip`) and no slim parts:
    /// `VJDeck-<version>.zip` and the parts are Apple silicon only.
    #if arch(arm64)
    nonisolated static let zipSuffix = ""
    nonisolated static let usesComponents = true
    nonisolated static let architecture = NSBundleExecutableArchitectureARM64
    #else
    nonisolated static let zipSuffix = "-x86_64"
    nonisolated static let usesComponents = false
    nonisolated static let architecture = NSBundleExecutableArchitectureX86_64
    #endif
    /// Enables Debug checks; never bypasses the install location check.
    private static let forceCheckKey = "forceUpdateCheck"
    #if DEBUG
    private static let enabledByDefault = false
    #else
    private static let enabledByDefault = true
    #endif

    struct Release: Decodable, Equatable {
        struct Asset: Decodable, Equatable {
            let name: String
            let downloadURL: URL
            enum CodingKeys: String, CodingKey { case name, downloadURL = "browser_download_url" }
        }
        let tagName: String
        let assets: [Asset]
        let prerelease: Bool
        let draft: Bool
        enum CodingKeys: String, CodingKey { case tagName = "tag_name", assets, prerelease, draft }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            tagName = try values.decode(String.self, forKey: .tagName)
            assets = try values.decode([Asset].self, forKey: .assets)
            prerelease = try values.decodeIfPresent(Bool.self, forKey: .prerelease) ?? false
            draft = try values.decodeIfPresent(Bool.self, forKey: .draft) ?? false
        }

        var version: String {
            tagName.hasPrefix("v") || tagName.hasPrefix("V") ? String(tagName.dropFirst()) : tagName
        }
        /// The full app zip. Older copies install only this one, and newer copies fall back to it.
        /// `VJDeck.dmg` next to it is for manual installs.
        var zipAsset: Asset? { asset(named: "\(AppUpdater.appName)-\(version)\(AppUpdater.zipSuffix).zip") }
        /// Lists the parts shipped as separate zips beside a slim app zip (see `ComponentManifest`).
        var componentsAsset: Asset? {
            AppUpdater.usesComponents ? asset(named: "\(AppUpdater.appName)-\(version)-components.json") : nil
        }
        func asset(named name: String) -> Asset? { assets.first { $0.name == name } }
        var pageURL: URL {
            URL(string: "https://github.com/\(AppUpdater.repository)/releases/tag/")!
                .appendingPathComponent(tagName)
        }
    }

    struct PendingInstall: Equatable {
        let version: String
        let app: URL
        let workDirectory: URL
    }

    enum UpdateError: LocalizedError {
        case http(Int, URL)
        case command(String, String)
        case invalidBundle(String)
        var errorDescription: String? {
            switch self {
            case .http(let status, let url): return "HTTP \(status) from \(url.absoluteString)"
            case .command(let command, let message): return "\(command) failed: \(message)"
            case .invalidBundle(let reason): return "Downloaded app is invalid: \(reason)"
            }
        }
    }

    @Published private(set) var pending: PendingInstall?
    @Published private(set) var availableRelease: Release?
    @Published private(set) var isDownloading = false
    @Published private(set) var updateMessage: String?
    /// Off: a new version is still looked for, but only offered as a manual download.
    @Published private(set) var updatesAutomatically: Bool
    /// Always Beta in a beta build, whose newest fixes matter more than the choice made before it.
    @Published private(set) var channel: UpdateChannel
    let currentVersion: String
    /// The version has a suffix, e.g. 1.11.0-b4.
    let isBetaBuild: Bool

    nonisolated static let updatesAutomaticallyKey = "automaticUpdates"
    nonisolated static let channelKey = "updateChannel"

    private let defaults: UserDefaults
    private let steps: Steps
    /// The running or last check.
    private var check: Task<Void, Never>?
    private var relaunchAfterInstall = false
    private var installerStarted = false

    init(
        defaults: UserDefaults = .standard,
        currentVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
        isInstalled: Bool = isSupportedInstallLocation(Bundle.main.bundleURL),
        steps: Steps = .live
    ) {
        self.defaults = defaults
        self.currentVersion = currentVersion
        self.steps = steps
        isBetaBuild = !Self.isStableVersion(currentVersion)
        updatesAutomatically = defaults.object(forKey: Self.updatesAutomaticallyKey) as? Bool ?? true
        if isBetaBuild {
            channel = .beta
            // Saved, so the stable version that follows stays on Beta until the user switches back.
            // A beta only opened from its DMG shares these settings with the installed copy, which
            // must not follow it.
            if isInstalled { defaults.set(UpdateChannel.beta.rawValue, forKey: Self.channelKey) }
        } else {
            channel = defaults.string(forKey: Self.channelKey).flatMap(UpdateChannel.init) ?? .stable
        }
    }

    var readyVersion: String? { pending?.version }
    var availableVersion: String? { availableRelease?.version }
    var isRestartingToUpdate: Bool { relaunchAfterInstall }

    nonisolated static var cacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.bada.VJDeck/Updates", isDirectory: true)
    }

    private static var failureFile: URL { cacheDirectory.appendingPathComponent("failed-version.txt") }
    nonisolated static let ownerFileName = "owner.pid"
    nonisolated static let installerFileName = "installer.pid"
    private nonisolated static let workerFileName = "worker.pid"
    private nonisolated static let targetFileName = "update-target.txt"
    nonisolated static func swapTool(in bundle: URL) -> URL {
        bundle.appendingPathComponent("Contents/Helpers/VJDeckUpdateSwap")
    }

    nonisolated static func isSupportedInstallLocation(_ bundle: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let parent = bundle.standardizedFileURL.deletingLastPathComponent()
        guard bundle.pathExtension == "app", !bundle.path.contains("/AppTranslocation/") else { return false }
        let locations = [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")]
        return locations.contains {
            parent.path == $0.standardizedFileURL.path
                && bundle.resolvingSymlinksInPath().deletingLastPathComponent().path == $0.resolvingSymlinksInPath().path
        }
    }

    private static var canReplaceInstalledApp: Bool {
        let bundle = Bundle.main.bundleURL
        return isSupportedInstallLocation(bundle)
            && FileManager.default.isWritableFile(atPath: bundle.deletingLastPathComponent().path)
            && FileManager.default.isExecutableFile(atPath: swapTool(in: bundle).path)
    }

    /// What a check does outside this class, replaced in tests.
    struct Steps {
        var isEnabled: @MainActor () -> Bool
        var latestRelease: (UpdateChannel) async throws -> Release?
        var canReplaceInstalledApp: @MainActor () -> Bool
        /// The version whose last installation failed.
        var failedVersion: @MainActor () -> String?
        var download: (_ release: Release, _ fullZip: Release.Asset) async throws -> PendingInstall

        static let live = Steps(
            isEnabled: { enabledByDefault || UserDefaults.standard.bool(forKey: forceCheckKey) },
            latestRelease: { try await fetchLatestRelease(on: $0) },
            canReplaceInstalledApp: { AppUpdater.canReplaceInstalledApp },
            failedVersion: { AppUpdater.failedVersion(at: failureFile) },
            download: { release, fullZip in
                try await downloadUpdate(
                    release,
                    fullZip: fullZip,
                    installed: Bundle.main.bundleURL,
                    bundleIdentifier: Bundle.main.bundleIdentifier ?? "",
                    cache: cacheDirectory
                )
            }
        )
    }

    func checkOnLaunch() {
        guard check == nil else { return }
        startCheck(afterCleanup: true)
    }

    func setUpdatesAutomatically(_ on: Bool) {
        guard on != updatesAutomatically else { return }
        updatesAutomatically = on
        defaults.set(on, forKey: Self.updatesAutomaticallyKey)
        checkAgain()
    }

    /// A beta build stays on Beta until a stable version is installed.
    func setChannel(_ newChannel: UpdateChannel) {
        guard newChannel != channel, !isBetaBuild else { return }
        channel = newChannel
        defaults.set(newChannel.rawValue, forKey: Self.channelKey)
        checkAgain()
    }

    /// Drops what the previous settings found, a finished download too, and checks with the new ones.
    private func checkAgain() {
        // The installer already works on the download.
        guard !installerStarted else { return }
        check?.cancel()
        if let pending { Self.discard(pending) }
        pending = nil
        availableRelease = nil
        updateMessage = nil
        isDownloading = false
        startCheck(afterCleanup: false)
    }

    private func startCheck(afterCleanup: Bool) {
        check = Task {
            if afterCleanup {
                let target = Bundle.main.bundleURL
                await Task.detached(priority: .utility) {
                    Self.cleanupAbandonedUpdates(in: Self.cacheDirectory, beside: target)
                }.value
            }
            guard !Task.isCancelled, steps.isEnabled() else { return }
            do {
                try await findUpdate()
            } catch {
                // A newer check owns the state now.
                guard !Task.isCancelled else { return }
                isDownloading = false
                if availableRelease != nil {
                    updateMessage = "Automatic download failed. You can download this version manually."
                }
                NSLog("AppUpdater: %@", error.localizedDescription)
            }
        }
    }

    private func findUpdate() async throws {
        let latest = try await steps.latestRelease(channel)
        try Task.checkCancellation()
        guard let release = latest, Self.isVersion(release.version, newerThan: currentVersion) else { return }
        availableRelease = release
        updateMessage = nil
        guard updatesAutomatically else {
            updateMessage = "Automatic updates are off. Download this version to install it manually."
            return
        }
        guard steps.canReplaceInstalledApp() else {
            updateMessage = "Download the new version and move VJDeck to Applications."
            return
        }
        guard let asset = release.zipAsset else {
            updateMessage = "This version is available as a manual download."
            return
        }
        if steps.failedVersion() == release.version {
            updateMessage = "Automatic installation failed. Download this version to install it manually."
            return
        }
        isDownloading = true
        let downloaded = try await steps.download(release, asset)
        guard !Task.isCancelled else {
            Self.discard(downloaded)
            return
        }
        pending = downloaded
        isDownloading = false
        NSLog("AppUpdater: %@ is ready to install", release.version)
    }

    /// Removes a download that will not be installed, off the main thread. If VJDeck quits first,
    /// the next launch removes it.
    private nonisolated static func discard(_ download: PendingInstall) {
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: download.workDirectory)
        }
    }

    func openDownloadPage() {
        if let url = availableRelease?.pageURL { NSWorkspace.shared.open(url) }
    }

    func restartToUpdate() {
        guard pending != nil else { return }
        relaunchAfterInstall = true
        NSApp.terminate(nil)
        // terminate returned, so the quit was cancelled. Install on the next quit without relaunching.
        relaunchAfterInstall = false
    }

    /// Start after quit confirmation, before allowing termination. The helper
    /// waits for this process to exit, including the normal state-saving hooks.
    @discardableResult
    func installPendingUpdateOnTermination() -> Bool {
        guard let pending, !installerStarted else { return true }
        guard steps.canReplaceInstalledApp() else {
            updateMessage = "Automatic installation is unavailable. Download this version to install it manually."
            self.pending = nil
            try? FileManager.default.removeItem(at: pending.workDirectory)
            return false
        }
        let process = Self.installerProcess(
            waitingFor: ProcessInfo.processInfo.processIdentifier,
            newApp: pending.app,
            target: Bundle.main.bundleURL,
            workDirectory: pending.workDirectory,
            version: pending.version, currentVersion: currentVersion,
            bundleIdentifier: Bundle.main.bundleIdentifier ?? "",
            swapTool: Self.swapTool(in: Bundle.main.bundleURL), failureFile: Self.failureFile,
            relaunch: relaunchAfterInstall
        )
        do {
            try Self.startInstaller(process, owning: pending.workDirectory)
            installerStarted = true
            return true
        } catch {
            try? Data(pending.version.utf8).write(to: Self.failureFile, options: .atomic)
            updateMessage = "Automatic installation failed. Download this version to install it manually."
            self.pending = nil
            try? FileManager.default.removeItem(at: pending.workDirectory)
            NSLog("AppUpdater: installer failed to start: %@", error.localizedDescription)
            return false
        }
    }

    // MARK: - GitHub / file operations

    /// Persist the helper's ownership before the app is allowed to exit. A new
    /// launch must see it even if the helper has not been scheduled yet.
    nonisolated static func startInstaller(_ process: Process, owning work: URL) throws {
        try process.run()
        do {
            try Data(String(process.processIdentifier).utf8)
                .write(to: work.appendingPathComponent(installerFileName), options: .atomic)
        } catch {
            if process.isRunning {
                let pid = process.processIdentifier
                if getpgid(pid) == pid { kill(-pid, SIGKILL) }
                else { kill(pid, SIGKILL) }
                process.waitUntilExit()
            }
            throw error
        }
    }

    /// Stage on the destination volume and verify again, then atomically exchange
    /// complete bundles. Interrupted copies or swaps leave a launchable target.
    nonisolated static func installerProcess(
        waitingFor pid: Int32,
        newApp: URL,
        target: URL,
        workDirectory: URL,
        version: String, currentVersion: String, bundleIdentifier: String,
        swapTool: URL, failureFile: URL,
        relaunch: Bool,
        opener: URL = URL(fileURLWithPath: "/usr/bin/open")
    ) -> Process {
        let script = """
        pid=$1 new=$2 target=$3 work=$4 version=$5 current=$6 identifier=$7 swap=$8 failure=$9
        shift 9
        relaunch=$1 opener=$2
        export PATH=/usr/bin:/bin:/usr/sbin:/sbin
        trap '' HUP TERM
        stage= locked=0
        lock="$target.update-lock"
        wait_for_parent() {
            while kill -0 "$pid" 2>/dev/null; do sleep 0.2; done
        }
        cleanup() {
            status=$?
            trap - EXIT
            # Even setup failures must wait before deleting the download or relaunching.
            wait_for_parent
            [ -z "$stage" ] || rm -rf "$stage"
            [ "$locked" = 0 ] || rm -f "$lock"
            rm -rf "$work"
            [ "$relaunch" != 1 ] || "$opener" "$target"
            exit "$status"
        }
        trap cleanup EXIT
        [ -f "$work/owner.pid" ] || printf '%s\\n' "$pid" > "$work/owner.pid" || exit 1
        [ -s "$work/installer.pid" ] || printf '%s\\n' "$$" > "$work/installer.pid" || exit 1
        wait_for_parent
        mkdir -p "$(dirname "$failure")" || exit 1
        exec >>"${failure%.txt}.log" 2>&1
        # Remains after an error or SIGKILL; the next launch offers manual installation.
        printf '%s\\n' "$version" > "$failure" || exit 1
        shlock -f "$lock" -p $$ || exit 1
        locked=1
        installed=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$target/Contents/Info.plist") || exit 1
        if [ "$installed" = "$version" ]; then rm -f "$failure"; exit 0; fi
        [ "$installed" = "$current" ] || exit 1
        stage=$(mktemp -d "$(dirname "$target")/.VJDeckUpdate.XXXXXX") || exit 1
        printf '%s\\n' "$target" > "$stage/update-target.txt" || exit 1
        printf '%s\\n' "$$" > "$stage/owner.pid" || exit 1
        ditto "$new" "$stage/VJDeck.app" || exit 1
        codesign --verify --deep --strict "$stage/VJDeck.app" || exit 1
        actual_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$stage/VJDeck.app/Contents/Info.plist") || exit 1
        actual_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$stage/VJDeck.app/Contents/Info.plist") || exit 1
        [ "$actual_id" = "$identifier" ] && [ "$actual_version" = "$version" ] || exit 1
        "$swap" "$stage/VJDeck.app" "$target" || exit 1
        # The staged path now contains the old app. Never remove the installed path.
        rm -f "$failure"
        exit 0
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "sh", String(pid), newApp.path, target.path, workDirectory.path,
                             version, currentVersion, bundleIdentifier, swapTool.path, failureFile.path,
                             relaunch ? "1" : "0", opener.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    /// A helper's process group can outlive the helper while ditto or the swap
    /// tool is still running. Treat permission-denied probes as alive as well.
    private nonisolated static func ownerIsAlive(_ pid: Int32) -> Bool {
        for identifier in [pid, -pid] {
            if kill(identifier, 0) == 0 || errno != ESRCH { return true }
        }
        return false
    }

    private nonisolated static func recordedPID(in directory: URL, fileName: String) -> Int32? {
        guard let text = try? String(contentsOf: directory.appendingPathComponent(fileName), encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else { return nil }
        return pid
    }

    /// Only remove marked directories belonging to exited jobs. Unmarked and
    /// symlinked directories are left alone; the installed bundle is never a candidate.
    nonisolated static func cleanupAbandonedUpdates(in cache: URL, beside target: URL) {
        let fm = FileManager.default
        func directories(in parent: URL) -> [URL] {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
            return ((try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: Array(keys))) ?? []).filter {
                guard let values = try? $0.resourceValues(forKeys: keys) else { return false }
                return values.isDirectory == true && values.isSymbolicLink != true
            }
        }
        func remove(_ directory: URL) {
            do { try fm.removeItem(at: directory) }
            catch { NSLog("AppUpdater: abandoned update cleanup failed: %@", error.localizedDescription) }
        }
        for directory in directories(in: cache) {
            guard let owner = recordedPID(in: directory, fileName: ownerFileName) else { continue }
            let owners = [owner] + [installerFileName, workerFileName].compactMap {
                recordedPID(in: directory, fileName: $0)
            }
            if !owners.contains(where: ownerIsAlive) { remove(directory) }
        }
        for directory in directories(in: target.deletingLastPathComponent()) {
            guard directory.lastPathComponent.hasPrefix(".VJDeckUpdate."),
                  let owner = recordedPID(in: directory, fileName: ownerFileName),
                  !ownerIsAlive(owner),
                  let recordedTarget = try? String(contentsOf: directory.appendingPathComponent(targetFileName), encoding: .utf8),
                  URL(fileURLWithPath: recordedTarget.trimmingCharacters(in: .newlines)).standardizedFileURL.path == target.standardizedFileURL.path else { continue }
            remove(directory)
        }
    }

    nonisolated static func failedVersion(at file: URL) -> String? {
        (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Downloads the zip into `work`, unpacks it, and checks bundle ID, version, and signature.
    nonisolated static func download(
        _ asset: Release.Asset,
        version: String,
        bundleIdentifier: String,
        into work: URL
    ) async throws -> PendingInstall {
        try await withWorkDirectory(work) {
            let extracted = work.appendingPathComponent("extracted")
            try await fetchZip(asset, unpackingInto: extracted, owning: work)
            let app = extracted.appendingPathComponent("\(appName).app")
            try await validate(app, version: version, bundleIdentifier: bundleIdentifier, owning: work)
            return PendingInstall(version: version, app: app, workDirectory: work)
        }
    }

    /// Each running copy owns its download, so another launch cannot remove it. `work` is
    /// removed when `body` throws.
    nonisolated static func withWorkDirectory(
        _ work: URL,
        _ body: () async throws -> PendingInstall
    ) async throws -> PendingInstall {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: work.path) else { throw UpdateError.invalidBundle("work directory is already in use") }
        try fm.createDirectory(at: work.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        do {
            try Data(String(ProcessInfo.processInfo.processIdentifier).utf8)
                .write(to: work.appendingPathComponent(ownerFileName), options: .atomic)
            return try await body()
        } catch {
            try? fm.removeItem(at: work)
            throw error
        }
    }

    /// Downloads `asset` into `work` and unpacks it into `folder`. The zip is removed afterwards.
    nonisolated static func fetchZip(_ asset: Release.Asset, unpackingInto folder: URL, owning work: URL) async throws {
        let fm = FileManager.default
        let (downloaded, response) = try await URLSession.shared.download(from: asset.downloadURL)
        if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
            try? fm.removeItem(at: downloaded)
            throw UpdateError.http(status, asset.downloadURL)
        }
        let zip = work.appendingPathComponent("\(UUID().uuidString).zip")
        try fm.moveItem(at: downloaded, to: zip)
        defer { try? fm.removeItem(at: zip) }
        try await run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", zip.path, folder.path], owning: work)
    }

    /// Checks bundle ID and version, then the whole bundle's signature including nested code.
    nonisolated static func validate(_ app: URL, version: String, bundleIdentifier: String, owning work: URL) async throws {
        guard let bundle = Bundle(url: app) else { throw UpdateError.invalidBundle("\(app.lastPathComponent) missing") }
        guard bundle.bundleIdentifier == bundleIdentifier else {
            throw UpdateError.invalidBundle("bundle ID \(bundle.bundleIdentifier ?? "-")")
        }
        let bundleVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        guard bundleVersion == version else {
            throw UpdateError.invalidBundle("version \(bundleVersion ?? "-") ≠ \(version)")
        }
        // An app built for the other kind of Mac would install and then never open.
        guard bundle.executableArchitectures?.contains(NSNumber(value: architecture)) == true else {
            throw UpdateError.invalidBundle("no code for this Mac's processor")
        }
        try await run(URL(fileURLWithPath: "/usr/bin/codesign"), ["--verify", "--deep", "--strict", app.path], owning: work)
    }

    nonisolated static func run(_ executable: URL, _ arguments: [String], owning work: URL) async throws {
        let workerFile = work.appendingPathComponent(workerFileName)
        defer { try? FileManager.default.removeItem(at: workerFile) }
        let output = try await WebVideoProcessRunner().run(
            command: WebVideoCommand(executableURL: executable, arguments: arguments),
            onLaunch: { pid in
                try? Data(String(pid).utf8).write(to: workerFile, options: .atomic)
            }, onStdoutLine: { _ in }
        )
        guard output.terminationStatus == 0 else { throw UpdateError.command(executable.lastPathComponent, output.stderr) }
    }
}
