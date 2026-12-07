import Foundation
import CryptoKit

struct WebVideoCacheMetadata: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 2

    let schemaVersion: Int
    let provider: WebVideoProvider
    let stableID: String
    let originalURL: String
    let displayTitle: String
    let finalFilename: String
    let fileSize: Int64
    let contentSHA256: String
    let formatID: String?
    let width: Int?
    let height: Int?
    let framesPerSecond: Double?
    let videoCodec: String?
    let audioCodec: String?
    let completedAt: Date
    let lastAccessedAt: Date?

    func replacingLastAccessedAt(_ date: Date?) -> WebVideoCacheMetadata {
        WebVideoCacheMetadata(
            schemaVersion: schemaVersion,
            provider: provider,
            stableID: stableID,
            originalURL: originalURL,
            displayTitle: displayTitle,
            finalFilename: finalFilename,
            fileSize: fileSize,
            contentSHA256: contentSHA256,
            formatID: formatID,
            width: width,
            height: height,
            framesPerSecond: framesPerSecond,
            videoCodec: videoCodec,
            audioCodec: audioCodec,
            completedAt: completedAt,
            lastAccessedAt: date
        )
    }
}

private struct WebVideoCacheCandidate: Equatable, Sendable {
    let metadata: WebVideoCacheMetadata
    let mediaURL: URL
    let fileSize: Int64
    let modificationDate: Date

    func matchesCacheContent(of other: WebVideoCacheCandidate) -> Bool {
        metadata.replacingLastAccessedAt(nil) == other.metadata.replacingLastAccessedAt(nil)
            && mediaURL == other.mediaURL
            && fileSize == other.fileSize
            && modificationDate == other.modificationDate
    }
}

private struct WebVideoAttemptMedia: Equatable, Sendable {
    let url: URL
    let fileSize: Int64
    let pathExtension: String
    let modificationDate: Date
}

private struct WebVideoEvictionCandidate {
    let entryURL: URL
    let entryPath: String
    let fileSize: Int64
    let lastAccessedAt: Date
}

private struct WebVideoHashKey: Hashable, Sendable {
    let path: String
    let fileSize: Int64
    let modificationDate: Date
}

private struct WebVideoHashJob {
    let id: UUID
    let task: Task<String?, Never>
    var waiters: [UUID: CheckedContinuation<String?, Never>]
}

private final class WebVideoCacheLeaseRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var entryPathByLeaseID: [UUID: String] = [:]

    func acquire(
        mediaURL: URL,
        rootDirectory: URL,
        owner: WebVideoCache
    ) -> WebVideoCacheLease? {
        let rootPath = rootDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        let mediaPath = mediaURL.standardizedFileURL.resolvingSymlinksInPath().path
        guard mediaPath.hasPrefix(rootPath + "/") else { return nil }

        let relativePath = String(mediaPath.dropFirst(rootPath.count + 1))
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: true)
        guard components.count >= 3,
              !components[0].hasPrefix(".") else { return nil }
        let entryPath = rootDirectory
            .appendingPathComponent(String(components[0]), isDirectory: true)
            .appendingPathComponent(String(components[1]), isDirectory: true)
            .standardizedFileURL.path

        let lease = WebVideoCacheLease(id: UUID(), owner: owner)
        lock.lock()
        guard FileManager.default.fileExists(atPath: mediaPath) else {
            lock.unlock()
            return nil
        }
        entryPathByLeaseID[lease.id] = entryPath
        lock.unlock()
        return lease
    }

    @discardableResult
    func release(_ lease: WebVideoCacheLease) -> Bool {
        lock.lock()
        let wasRegistered = entryPathByLeaseID.removeValue(forKey: lease.id) != nil
        lock.unlock()
        return wasRegistered
    }

    func withDeletionPermission(
        for entryPath: String,
        operation: () throws -> Void
    ) rethrows -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !entryPathByLeaseID.values.contains(entryPath) else { return false }
        try operation()
        return true
    }
}

actor WebVideoCache {
    static let shared = WebVideoCache()

    nonisolated private let rootDirectory: URL
    nonisolated private let leaseRegistry: WebVideoCacheLeaseRegistry
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var inFlightHashes: [WebVideoHashKey: WebVideoHashJob] = [:]
    private var activeAttemptPaths: Set<String> = []

    init(
        rootDirectory: URL = WebVideoCache.defaultRootDirectory(),
        fileManager: FileManager = .default
    ) {
        self.rootDirectory = rootDirectory.standardizedFileURL
        self.leaseRegistry = WebVideoCacheLeaseRegistry()
        self.fileManager = fileManager
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder.dateDecodingStrategy = .iso8601
    }

    nonisolated func acquireLease(for mediaURL: URL) -> WebVideoCacheLease? {
        leaseRegistry.acquire(
            mediaURL: mediaURL,
            rootDirectory: rootDirectory,
            owner: self
        )
    }

    nonisolated func releaseLease(_ lease: WebVideoCacheLease) {
        guard lease.owner === self else {
            lease.owner.releaseLease(lease)
            return
        }
        guard leaseRegistry.release(lease) else { return }
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.enforceCurrentLimitAfterLeaseRelease()
        }
    }

    private func enforceCurrentLimitAfterLeaseRelease() {
        guard let maximumBytes = WebVideoCachePolicy.currentMaximumBytes() else { return }
        _ = try? enforceLimit(maximumBytes: maximumBytes)
    }

    nonisolated static func defaultRootDirectory(
        fileManager: FileManager = .default
    ) -> URL {
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return caches
            .appendingPathComponent("VJDeck", isDirectory: true)
            .appendingPathComponent("web-media", isDirectory: true)
    }

    func ensureRootDirectory() throws -> URL {
        try fileManager.createDirectory(
            at: rootDirectory,
            withIntermediateDirectories: true
        )
        return rootDirectory
    }

    func usage() -> WebVideoCacheUsage {
        WebVideoCacheUsage(
            totalBytes: directorySize(at: rootDirectory),
            entryCount: committedEntryDirectories().count
        )
    }

    /// Removes committed cache entries while preserving media currently loaded
    /// by a deck. Active attempts are retained; orphaned attempt/commit staging
    /// from an interrupted process is removed.
    func clearCache(
        excluding protectedMediaURLs: Set<URL>
    ) throws -> WebVideoCacheClearResult {
        let entries = committedEntryDirectories()
        let urlProtectedPaths = Set(entries.compactMap { entry -> String? in
            let entryPath = entry.standardizedFileURL.resolvingSymlinksInPath().path
            return protectedMediaURLs.contains(where: {
                $0.standardizedFileURL.resolvingSymlinksInPath().path
                    .hasPrefix(entryPath + "/")
            }) ? entryPath : nil
        })
        var protectedPaths = urlProtectedPaths

        var removedBytes: Int64 = 0
        var removedEntryCount = 0
        for entry in entries {
            let entryPath = entry.standardizedFileURL.resolvingSymlinksInPath().path
            guard !protectedPaths.contains(entryPath) else { continue }
            let removed = try leaseRegistry.withDeletionPermission(for: entryPath) {
                removedBytes += directorySize(at: entry)
                cancelHashJobs(under: entry)
                try fileManager.removeItem(at: entry)
            }
            if removed {
                removedEntryCount += 1
            } else {
                protectedPaths.insert(entryPath)
            }
        }

        for attempt in childItems(at: attemptsRoot) {
            let path = attempt.standardizedFileURL.resolvingSymlinksInPath().path
            guard !activeAttemptPaths.contains(path) else { continue }
            removedBytes += itemSize(at: attempt)
            try fileManager.removeItem(at: attempt)
        }

        // commitVerified never suspends while staging, so anything left here is
        // orphaned from an interrupted process and is safe to remove.
        for stagingItem in childItems(at: commitsRoot) {
            removedBytes += itemSize(at: stagingItem)
            try fileManager.removeItem(at: stagingItem)
        }

        return WebVideoCacheClearResult(
            removedBytes: removedBytes,
            removedEntryCount: removedEntryCount,
            protectedEntryCount: protectedPaths.count,
            activeAttemptCount: activeAttemptPaths.count
        )
    }

    func enforceLimit(
        maximumBytes: Int64?,
        excluding protectedMediaURLs: Set<URL> = []
    ) throws -> WebVideoCacheEvictionResult {
        var candidates = committedEntryDirectories().map { entry in
            let metadata = cacheMetadata(at: entry)
            return WebVideoEvictionCandidate(
                entryURL: entry,
                entryPath: entry.standardizedFileURL.resolvingSymlinksInPath().path,
                fileSize: directorySize(at: entry),
                lastAccessedAt: metadata?.lastAccessedAt
                    ?? metadata?.completedAt
                    ?? .distantPast
            )
        }
        var remainingBytes = candidates.reduce(Int64(0)) { $0 + $1.fileSize }
        guard let maximumBytes else {
            return WebVideoCacheEvictionResult(
                removedBytes: 0,
                removedEntryCount: 0,
                remainingBytes: remainingBytes,
                protectedEntryCount: 0
            )
        }

        let urlProtectedPaths = Set(candidates.compactMap { candidate -> String? in
            protectedMediaURLs.contains(where: {
                $0.standardizedFileURL.resolvingSymlinksInPath().path
                    .hasPrefix(candidate.entryPath + "/")
            }) ? candidate.entryPath : nil
        })
        var protectedPaths = urlProtectedPaths
        var removedBytes: Int64 = 0
        var removedEntryCount = 0
        candidates.sort { $0.lastAccessedAt < $1.lastAccessedAt }

        for candidate in candidates where remainingBytes > maximumBytes {
            guard !protectedPaths.contains(candidate.entryPath) else { continue }
            let removed = try leaseRegistry.withDeletionPermission(for: candidate.entryPath) {
                cancelHashJobs(under: candidate.entryURL)
                try fileManager.removeItem(at: candidate.entryURL)
            }
            if removed {
                removedBytes += candidate.fileSize
                remainingBytes -= candidate.fileSize
                removedEntryCount += 1
            } else {
                protectedPaths.insert(candidate.entryPath)
            }
        }

        return WebVideoCacheEvictionResult(
            removedBytes: removedBytes,
            removedEntryCount: removedEntryCount,
            remainingBytes: remainingBytes,
            protectedEntryCount: protectedPaths.count
        )
    }

    func createAttemptDirectory() throws -> URL {
        let directory = attemptsRoot
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        activeAttemptPaths.insert(directory.standardizedFileURL.path)
        return directory
    }

    func lookup(
        _ source: WebVideoSource,
        acquiringLease: Bool = false
    ) async -> WebVideoDownloadResult? {
        guard let candidate = cacheCandidate(for: source),
              let contentSHA256 = await sharedFileSHA256(for: candidate),
              !Task.isCancelled,
              contentSHA256 == candidate.metadata.contentSHA256,
              let currentCandidate = cacheCandidate(for: source),
              currentCandidate.matchesCacheContent(of: candidate) else { return nil }

        let cacheLease: WebVideoCacheLease?
        if acquiringLease {
            guard let lease = leaseRegistry.acquire(
                mediaURL: currentCandidate.mediaURL,
                rootDirectory: rootDirectory,
                owner: self
            ) else { return nil }
            cacheLease = lease
        } else {
            cacheLease = nil
        }
        recordAccess(for: currentCandidate, at: Date())

        return WebVideoDownloadResult(
            provider: source.provider,
            sourceURL: source.sourceURL,
            stableID: source.stableID,
            title: currentCandidate.metadata.displayTitle,
            localURL: currentCandidate.mediaURL,
            cacheLease: cacheLease
        )
    }

    private func cacheCandidate(for source: WebVideoSource) -> WebVideoCacheCandidate? {
        let entry = entryDirectory(for: source)
        let metadataURL = entry.appendingPathComponent("metadata.json")
        guard let metadataValues = try? metadataURL.resourceValues(forKeys: [
                .isRegularFileKey,
                .fileSizeKey
              ]),
              metadataValues.isRegularFile == true,
              let metadataSize = metadataValues.fileSize,
              metadataSize > 0,
              metadataSize <= 1_048_576,
              let data = try? Data(contentsOf: metadataURL),
              let metadata = try? decoder.decode(WebVideoCacheMetadata.self, from: data),
              metadata.schemaVersion == WebVideoCacheMetadata.currentSchemaVersion,
              metadata.provider == source.provider,
              metadata.stableID == source.stableID,
              isSafeMediaFilename(metadata.finalFilename),
              isValidSHA256(metadata.contentSHA256),
              metadata.fileSize > 0 else { return nil }

        let mediaURL = entry.appendingPathComponent(metadata.finalFilename)
        let resolvedMediaURL = mediaURL.resolvingSymlinksInPath()
        guard isDescendant(resolvedMediaURL, of: entry) else { return nil }
        guard let values = try? resolvedMediaURL.resourceValues(forKeys: [
            .isRegularFileKey,
            .fileSizeKey,
            .contentModificationDateKey
        ]),
              values.isRegularFile == true,
              let fileSize = values.fileSize,
              Int64(fileSize) == metadata.fileSize,
              let modificationDate = values.contentModificationDate else { return nil }

        return WebVideoCacheCandidate(
            metadata: metadata,
            mediaURL: resolvedMediaURL,
            fileSize: Int64(fileSize),
            modificationDate: modificationDate
        )
    }

    private func cacheMetadata(at entry: URL) -> WebVideoCacheMetadata? {
        let metadataURL = entry.appendingPathComponent("metadata.json")
        guard let values = try? metadataURL.resourceValues(forKeys: [
            .isRegularFileKey,
            .fileSizeKey
        ]),
              values.isRegularFile == true,
              let fileSize = values.fileSize,
              fileSize > 0,
              fileSize <= 1_048_576,
              let data = try? Data(contentsOf: metadataURL) else { return nil }
        return try? decoder.decode(WebVideoCacheMetadata.self, from: data)
    }

    private func recordAccess(for candidate: WebVideoCacheCandidate, at date: Date) {
        let updated = candidate.metadata.replacingLastAccessedAt(date)
        let metadataURL = candidate.mediaURL
            .deletingLastPathComponent()
            .appendingPathComponent("metadata.json")
        try? encoder.encode(updated).write(to: metadataURL, options: .atomic)
    }

    func commit(
        source: WebVideoSource,
        reportedResult: WebVideoReportedResult,
        attemptDirectory: URL,
        acquiringLease: Bool = false
    ) async throws -> WebVideoDownloadResult {
        try Task.checkCancellation()
        if let cached = await lookup(source, acquiringLease: acquiringLease) {
            do {
                try Task.checkCancellation()
            } catch {
                if let lease = cached.cacheLease {
                    releaseLease(lease)
                }
                throw error
            }
            try? discardAttemptDirectory(attemptDirectory)
            return cached
        }

        guard let initialMedia = attemptMedia(
            reportedResult: reportedResult,
            attemptDirectory: attemptDirectory
        ),
              let contentSHA256 = await Self.fileSHA256(for: initialMedia.url) else {
            throw WebVideoDownloadError.invalidOutput
        }
        try Task.checkCancellation()
        guard attemptMedia(
            reportedResult: reportedResult,
            attemptDirectory: attemptDirectory
        ) == initialMedia else {
            throw WebVideoDownloadError.invalidOutput
        }

        // Another deck may have committed the same video while this attempt's
        // hash was running. Reuse it so a later container cannot invalidate the
        // first caller's returned path.
        if let cached = await lookup(source, acquiringLease: acquiringLease) {
            do {
                try Task.checkCancellation()
            } catch {
                if let lease = cached.cacheLease {
                    releaseLease(lease)
                }
                throw error
            }
            try? discardAttemptDirectory(attemptDirectory)
            return cached
        }
        try Task.checkCancellation()
        return try commitVerified(
            source: source,
            reportedResult: reportedResult,
            attemptDirectory: attemptDirectory,
            media: initialMedia,
            contentSHA256: contentSHA256,
            acquiringLease: acquiringLease
        )
    }

    private func attemptMedia(
        reportedResult: WebVideoReportedResult,
        attemptDirectory: URL
    ) -> WebVideoAttemptMedia? {
        let normalizedAttempt = attemptDirectory.standardizedFileURL
            .resolvingSymlinksInPath()
        guard isDescendant(normalizedAttempt, of: attemptsRoot) else { return nil }

        let reportedURL = URL(fileURLWithPath: reportedResult.filePath)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        guard isDescendant(reportedURL, of: normalizedAttempt),
              let values = try? reportedURL.resourceValues(forKeys: [
                .isRegularFileKey,
                .fileSizeKey,
                .contentModificationDateKey
              ]),
              values.isRegularFile == true,
              let integerFileSize = values.fileSize,
              integerFileSize > 0,
              let modificationDate = values.contentModificationDate else { return nil }

        let pathExtension = reportedURL.pathExtension.lowercased()
        guard isSafePathExtension(pathExtension) else { return nil }

        return WebVideoAttemptMedia(
            url: reportedURL,
            fileSize: Int64(integerFileSize),
            pathExtension: pathExtension,
            modificationDate: modificationDate
        )
    }

    private func commitVerified(
        source: WebVideoSource,
        reportedResult: WebVideoReportedResult,
        attemptDirectory: URL,
        media: WebVideoAttemptMedia,
        contentSHA256: String,
        acquiringLease: Bool
    ) throws -> WebVideoDownloadResult {
        let finalFilename = "media.\(media.pathExtension)"
        let completedAt = Date()
        let metadata = WebVideoCacheMetadata(
            schemaVersion: WebVideoCacheMetadata.currentSchemaVersion,
            provider: source.provider,
            stableID: source.stableID,
            originalURL: source.sourceURL.absoluteString,
            displayTitle: reportedResult.title,
            finalFilename: finalFilename,
            fileSize: media.fileSize,
            contentSHA256: contentSHA256,
            formatID: reportedResult.formatID,
            width: reportedResult.width,
            height: reportedResult.height,
            framesPerSecond: reportedResult.framesPerSecond,
            videoCodec: reportedResult.videoCodec,
            audioCodec: reportedResult.audioCodec,
            completedAt: completedAt,
            lastAccessedAt: completedAt
        )

        let stagingDirectory = commitsRoot
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destinationEntry = entryDirectory(for: source)
        do {
            try fileManager.createDirectory(
                at: stagingDirectory,
                withIntermediateDirectories: true
            )
            let stagedMedia = stagingDirectory.appendingPathComponent(finalFilename)
            try fileManager.moveItem(at: media.url, to: stagedMedia)

            let metadataTemporary = stagingDirectory
                .appendingPathComponent(".metadata.\(UUID().uuidString).tmp")
            try encoder.encode(metadata).write(to: metadataTemporary)
            try fileManager.moveItem(
                at: metadataTemporary,
                to: stagingDirectory.appendingPathComponent("metadata.json")
            )

            try fileManager.createDirectory(
                at: destinationEntry.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if fileManager.fileExists(atPath: destinationEntry.path) {
                try fileManager.removeItem(at: destinationEntry)
            }
            try fileManager.moveItem(at: stagingDirectory, to: destinationEntry)
            try? discardAttemptDirectory(attemptDirectory)
        } catch {
            try? fileManager.removeItem(at: stagingDirectory)
            throw WebVideoDownloadError.invalidOutput
        }

        let localURL = destinationEntry.appendingPathComponent(finalFilename)
        let cacheLease: WebVideoCacheLease?
        if acquiringLease {
            guard let lease = leaseRegistry.acquire(
                mediaURL: localURL,
                rootDirectory: rootDirectory,
                owner: self
            ) else {
                throw WebVideoDownloadError.invalidOutput
            }
            cacheLease = lease
        } else {
            cacheLease = nil
        }

        return WebVideoDownloadResult(
            provider: source.provider,
            sourceURL: source.sourceURL,
            stableID: source.stableID,
            title: reportedResult.title,
            localURL: localURL,
            cacheLease: cacheLease
        )
    }

    func discardAttemptDirectory(_ directory: URL) throws {
        let normalized = directory.standardizedFileURL.resolvingSymlinksInPath()
        guard isDescendant(normalized, of: attemptsRoot) else {
            throw WebVideoDownloadError.invalidOutput
        }
        activeAttemptPaths.remove(normalized.path)
        if fileManager.fileExists(atPath: normalized.path) {
            try fileManager.removeItem(at: normalized)
        }
    }

    private func childItems(at directory: URL) -> [URL] {
        (try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey],
            options: [.skipsSubdirectoryDescendants]
        )) ?? []
    }

    private func itemSize(at url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: [
            .isDirectoryKey,
            .isRegularFileKey,
            .fileSizeKey
        ]) else { return 0 }
        if values.isDirectory == true {
            return directorySize(at: url)
        }
        return values.isRegularFile == true ? Int64(values.fileSize ?? 0) : 0
    }

    private func committedEntryDirectories() -> [URL] {
        guard let providers = try? fileManager.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsSubdirectoryDescendants]
        ) else { return [] }

        return providers
            .filter { !$0.lastPathComponent.hasPrefix(".") }
            .flatMap { provider -> [URL] in
                guard let values = try? provider.resourceValues(forKeys: [.isDirectoryKey]),
                      values.isDirectory == true else { return [] }
                return (try? fileManager.contentsOfDirectory(
                    at: provider,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsSubdirectoryDescendants]
                ))?.filter {
                    (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                } ?? []
            }
    }

    private func directorySize(at directory: URL) -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsPackageDescendants]
        ) else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [
                .isRegularFileKey,
                .fileSizeKey
            ]), values.isRegularFile == true,
                  let fileSize = values.fileSize else { continue }
            total += Int64(fileSize)
        }
        return total
    }

    private func cancelHashJobs(under directory: URL) {
        let prefix = directory.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        let keys = inFlightHashes.keys.filter { $0.path.hasPrefix(prefix) }
        for key in keys {
            guard let job = inFlightHashes.removeValue(forKey: key) else { continue }
            job.task.cancel()
            for continuation in job.waiters.values {
                continuation.resume(returning: nil)
            }
        }
    }

    private var attemptsRoot: URL {
        rootDirectory.appendingPathComponent(".attempts", isDirectory: true)
    }

    private var commitsRoot: URL {
        rootDirectory.appendingPathComponent(".commits", isDirectory: true)
    }

    private func entryDirectory(for source: WebVideoSource) -> URL {
        rootDirectory
            .appendingPathComponent(source.provider.rawValue, isDirectory: true)
            .appendingPathComponent(source.stableID, isDirectory: true)
    }

    private func isSafeMediaFilename(_ filename: String) -> Bool {
        filename.hasPrefix("media.")
            && !filename.contains("/")
            && !filename.contains(":")
            && isSafePathExtension(String(filename.dropFirst("media.".count)))
    }

    private func isSafePathExtension(_ pathExtension: String) -> Bool {
        !pathExtension.isEmpty
            && pathExtension.count <= 10
            && pathExtension.unicodeScalars.allSatisfy {
                $0.isASCII && CharacterSet.alphanumerics.contains($0)
            }
    }

    private func isValidSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (0x30...0x39).contains($0) || (0x61...0x66).contains($0)
        }
    }

    private func sharedFileSHA256(for candidate: WebVideoCacheCandidate) async -> String? {
        let key = WebVideoHashKey(
            path: candidate.mediaURL.standardizedFileURL.path,
            fileSize: candidate.fileSize,
            modificationDate: candidate.modificationDate
        )
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                registerHashWaiter(
                    key: key,
                    url: candidate.mediaURL,
                    waiterID: waiterID,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task { await self.cancelHashWaiter(key: key, waiterID: waiterID) }
        }
    }

    private func registerHashWaiter(
        key: WebVideoHashKey,
        url: URL,
        waiterID: UUID,
        continuation: CheckedContinuation<String?, Never>
    ) {
        guard !Task.isCancelled else {
            continuation.resume(returning: nil)
            return
        }

        if var job = inFlightHashes[key] {
            job.waiters[waiterID] = continuation
            inFlightHashes[key] = job
            return
        }

        let jobID = UUID()
        let task = Task.detached(priority: .utility) {
            Self.calculateFileSHA256(for: url)
        }
        inFlightHashes[key] = WebVideoHashJob(
            id: jobID,
            task: task,
            waiters: [waiterID: continuation]
        )
        Task { [weak self] in
            let result = await task.value
            await self?.completeHashJob(key: key, jobID: jobID, result: result)
        }
    }

    private func cancelHashWaiter(key: WebVideoHashKey, waiterID: UUID) {
        guard var job = inFlightHashes[key],
              let continuation = job.waiters.removeValue(forKey: waiterID) else { return }
        continuation.resume(returning: nil)
        if job.waiters.isEmpty {
            inFlightHashes.removeValue(forKey: key)
            job.task.cancel()
        } else {
            inFlightHashes[key] = job
        }
    }

    private func completeHashJob(
        key: WebVideoHashKey,
        jobID: UUID,
        result: String?
    ) {
        guard let job = inFlightHashes[key], job.id == jobID else { return }
        inFlightHashes.removeValue(forKey: key)
        for continuation in job.waiters.values {
            continuation.resume(returning: result)
        }
    }

    private nonisolated static func fileSHA256(for url: URL) async -> String? {
        let hashingTask = Task.detached(priority: .utility) { () -> String? in
            calculateFileSHA256(for: url)
        }
        return await withTaskCancellationHandler {
            await hashingTask.value
        } onCancel: {
            hashingTask.cancel()
        }
    }

    private nonisolated static func calculateFileSHA256(for url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        do {
            while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
                guard !Task.isCancelled else { return nil }
                hasher.update(data: data)
            }
        } catch {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func isDescendant(_ candidate: URL, of directory: URL) -> Bool {
        let candidatePath = candidate.standardizedFileURL.path
        let directoryPath = directory.standardizedFileURL.resolvingSymlinksInPath().path
        return candidatePath.hasPrefix(directoryPath + "/")
    }
}
