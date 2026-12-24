import Foundation
import Security

/// Large parts of the bundle that rarely change (Chromium Embedded Framework, Deno) are left out of
/// a slim app zip. An update reuses the installed copy of a part when its code directory hash
/// matches, and downloads only the parts that changed: from the manifest's `url` (Deno from Deno's
/// own release, other parts from vjdeck/cef, uploaded once per version), or from the
/// app release's `asset` in releases made before parts moved out.
///
/// The release script writes `VJDeck-<version>-components.json`. It is only an optimization:
/// any failure falls back to the full `VJDeck-<version>.zip`, and the assembled bundle must pass
/// the same checks as the full one. The app's own seal records each part's hash, so a part from
/// another build cannot pass `codesign --verify --deep --strict`.
struct ComponentManifest: Decodable, Equatable {
    struct Component: Decodable, Equatable {
        /// For logs, e.g. "CEF".
        let name: String
        /// Bundle-relative path, e.g. "Contents/Helpers/deno".
        let path: String
        /// The part's code directory hash in lowercase hex, as `codesign -d -vvv` prints `CDHash=`.
        let cdhash: String
        /// Name of the zip that holds the part itself at its top level, e.g. `deno` or `X.framework/…`.
        /// Without `url`, a release asset of this name.
        let asset: String
        /// Where that zip downloads from. Absent in releases made before parts moved out of them.
        let url: URL?

        /// The part's location inside `bundle`. Paths that leave `Contents` are rejected.
        func location(in bundle: URL) throws -> URL {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count >= 2, parts[0] == "Contents",
                  !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
                throw AppUpdater.UpdateError.invalidBundle("component path \(path)")
            }
            return bundle.appendingPathComponent(path)
        }
    }

    static let supportedFormat = 1

    /// Parts download over HTTPS from VJDeck's own repositories or Deno's releases only. The hash
    /// check would reject anything else anyway; this keeps a bad manifest from fetching elsewhere.
    static func isAllowedDownload(_ url: URL) -> Bool {
        guard url.scheme == "https", url.host == "github.com", url.user == nil, url.password == nil,
              url.port == nil, !url.pathComponents.contains("..") else { return false }
        return url.path.hasPrefix("/vjdeck/") || url.path.hasPrefix("/denoland/deno/releases/download/")
    }
    let format: Int
    /// Release asset holding `VJDeck.app` without the parts below.
    let slim: String
    let components: [Component]
}

extension AppUpdater {
    /// Tries the slim zip plus changed parts first. Any failure there falls back to the full zip.
    nonisolated static func downloadUpdate(
        _ release: Release,
        fullZip: Release.Asset,
        installed: URL,
        bundleIdentifier: String,
        cache: URL
    ) async throws -> PendingInstall {
        if let manifest = release.componentsAsset {
            do {
                return try await downloadComponents(
                    manifest: manifest, release: release, installed: installed,
                    bundleIdentifier: bundleIdentifier, into: newWorkDirectory(in: cache)
                )
            } catch {
                try Task.checkCancellation()
                NSLog("AppUpdater: component update failed, downloading the full app: %@", error.localizedDescription)
            }
        }
        return try await download(fullZip, version: release.version, bundleIdentifier: bundleIdentifier,
                                  into: newWorkDirectory(in: cache))
    }

    nonisolated static func newWorkDirectory(in cache: URL) -> URL {
        cache.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    /// Assembles the new bundle from the slim zip and each part, then checks it like a full download.
    nonisolated static func downloadComponents(
        manifest manifestAsset: Release.Asset,
        release: Release,
        installed: URL,
        bundleIdentifier: String,
        into work: URL
    ) async throws -> PendingInstall {
        try await withWorkDirectory(work) {
            let (data, response) = try await URLSession.shared.data(from: manifestAsset.downloadURL)
            if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 {
                throw UpdateError.http(status, manifestAsset.downloadURL)
            }
            let manifest = try JSONDecoder().decode(ComponentManifest.self, from: data)
            guard manifest.format == ComponentManifest.supportedFormat else {
                throw UpdateError.invalidBundle("component manifest format \(manifest.format)")
            }
            guard let slim = release.asset(named: manifest.slim) else {
                throw UpdateError.invalidBundle("\(manifest.slim) missing from the release")
            }
            let extracted = work.appendingPathComponent("extracted")
            try await fetchZip(slim, unpackingInto: extracted, owning: work)
            let app = extracted.appendingPathComponent("\(appName).app")
            for component in manifest.components {
                try await place(component, of: release, into: app, reusingFrom: installed, owning: work)
            }
            try await validate(app, version: release.version, bundleIdentifier: bundleIdentifier, owning: work)
            return PendingInstall(version: release.version, app: app, workDirectory: work)
        }
    }

    /// Copies the installed part when it is intact and identical, or downloads it otherwise.
    private nonisolated static func place(
        _ component: ComponentManifest.Component,
        of release: Release,
        into app: URL,
        reusingFrom installed: URL,
        owning work: URL
    ) async throws {
        let fm = FileManager.default
        let destination = try component.location(in: app)
        guard (try? fm.attributesOfItem(atPath: destination.path)) == nil else {
            throw UpdateError.invalidBundle("\(component.name) is already in the slim app")
        }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

        let current = try component.location(in: installed)
        if hasValidSignature(current, cdhash: component.cdhash) {
            try await run(URL(fileURLWithPath: "/usr/bin/ditto"), [current.path, destination.path], owning: work)
            // A copy installed from the DMG can carry quarantine, which a downloaded update never has.
            // ditto keeps it even with --noqtn, so remove it here.
            try removeQuarantine(under: destination)
            NSLog("AppUpdater: reused the installed %@", component.name)
            return
        }

        let asset: Release.Asset
        if let url = component.url {
            guard ComponentManifest.isAllowedDownload(url) else {
                throw UpdateError.invalidBundle("\(component.name) download \(url.absoluteString)")
            }
            asset = Release.Asset(name: component.asset, downloadURL: url)
        } else if let attached = release.asset(named: component.asset) {
            asset = attached
        } else {
            throw UpdateError.invalidBundle("\(component.asset) missing from the release")
        }
        let folder = work.appendingPathComponent("component-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: folder) }
        try await fetchZip(asset, unpackingInto: folder, owning: work)
        let downloaded = folder.appendingPathComponent(destination.lastPathComponent)
        guard hasValidSignature(downloaded, cdhash: component.cdhash) else {
            throw UpdateError.invalidBundle("\(component.asset) does not match the manifest")
        }
        try fm.moveItem(at: downloaded, to: destination)
        NSLog("AppUpdater: downloaded %@", component.name)
    }

    /// Removes `com.apple.quarantine` from `item` and everything inside it, without following symlinks.
    nonisolated static func removeQuarantine(under item: URL) throws {
        var paths = [item.path]
        if let enumerator = FileManager.default.enumerator(atPath: item.path) {
            while let relative = enumerator.nextObject() as? String {
                paths.append(item.appendingPathComponent(relative).path)
            }
        }
        for path in paths where removexattr(path, "com.apple.quarantine", XATTR_NOFOLLOW) != 0 && errno != ENOATTR {
            throw UpdateError.command("removexattr", "\(path): \(String(cString: strerror(errno)))")
        }
    }

    /// True when `item` is signed with code directory hash `cdhash` and its contents still match
    /// that signature. A missing, modified, or differently built part is false.
    nonisolated static func hasValidSignature(_ item: URL, cdhash: String) -> Bool {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(item as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else { return false }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &information) == errSecSuccess,
              let unique = (information as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
              unique.map({ String(format: "%02x", $0) }).joined() == cdhash.lowercased() else { return false }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        return SecStaticCodeCheckValidityWithErrors(code, flags, nil, nil) == errSecSuccess
    }
}
