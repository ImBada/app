import Foundation

/// Which releases an installed copy updates to.
enum UpdateChannel: String, CaseIterable, Identifiable {
    /// Finished versions only.
    case stable
    /// The newest version, beta or stable.
    case beta

    var id: Self { self }
    var title: String {
        switch self {
        case .stable: return "Stable"
        case .beta: return "Beta"
        }
    }
}

extension AppUpdater {
    /// The release a copy on `channel` should have, or nil when there is none.
    nonisolated static func fetchLatestRelease(on channel: UpdateChannel) async throws -> Release? {
        let releases = "https://api.github.com/repos/\(repository)/releases"
        let decoder = JSONDecoder()
        switch channel {
        case .stable:
            // GitHub's latest release is never a prerelease.
            guard let data = try await fetchJSON("\(releases)/latest") else { return nil }
            return newestRelease(in: [try decoder.decode(Release.self, from: data)], on: channel)
        case .beta:
            guard let data = try await fetchJSON("\(releases)?per_page=30") else { return nil }
            return newestRelease(in: try decoder.decode([Release].self, from: data), on: channel)
        }
    }

    /// The highest version, not the last one published: a fix for an older stable version can come
    /// out after a beta of the next one.
    nonisolated static func newestRelease(in releases: [Release], on channel: UpdateChannel) -> Release? {
        releases
            .filter { release in
                guard !release.draft, versionParts(release.version) != nil else { return false }
                if !release.prerelease, isStableVersion(release.version) { return true }
                // A beta may be built for the other kind of Mac only; the one before it still counts.
                return channel == .beta && release.zipAsset != nil
            }
            .max { isVersion($1.version, newerThan: $0.version) }
    }

    /// Nil when there is nothing at `address` (404).
    private nonisolated static func fetchJSON(_ address: String) async throws -> Data? {
        guard let url = URL(string: address) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        if status == 404 { return nil }
        guard status == 200 else { throw UpdateError.http(status, url) }
        return data
    }

    // MARK: - Versions

    /// "1.11.0" is stable; "1.11.0-b4" is a beta.
    nonisolated static func isStableVersion(_ version: String) -> Bool {
        versionParts(version).map { $0.suffix == nil } ?? false
    }

    /// Compares numbers part by part; missing parts count as zero (1.5 == 1.5.0). A beta comes
    /// before its stable version, and beta numbers compare as numbers: 1.11.0-b4 < 1.11.0-b10 < 1.11.0.
    /// False when either version can't be read.
    nonisolated static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        guard let a = versionParts(candidate), let b = versionParts(current) else { return false }
        for i in 0..<max(a.numbers.count, b.numbers.count) {
            let x = i < a.numbers.count ? a.numbers[i] : 0, y = i < b.numbers.count ? b.numbers[i] : 0
            if x != y { return x > y }
        }
        switch (a.suffix, b.suffix) {
        case (nil, let other): return other != nil
        case (_, nil): return false
        case (let x?, let y?): return x.compare(y, options: [.numeric, .caseInsensitive]) == .orderedDescending
        }
    }

    /// `1.11.0-b4` → [1, 11, 0] and "b4". Nil for anything else.
    private nonisolated static func versionParts(_ version: String) -> (numbers: [Int], suffix: String?)? {
        let halves = version.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        var numbers: [Int] = []
        for part in halves[0].split(separator: ".", omittingEmptySubsequences: false) {
            guard !part.isEmpty, part.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }), let value = Int(part) else { return nil }
            numbers.append(value)
        }
        guard halves.count == 2 else { return (numbers, nil) }
        let suffix = halves[1]
        guard !suffix.isEmpty,
              suffix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else { return nil }
        return (numbers, String(suffix))
    }
}
