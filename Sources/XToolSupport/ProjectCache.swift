import ConcurrencyExtras
import Dependencies
import Foundation
import Projserver
import XCLIUtils
import XUtils

/// A project's directory in xtool's cache. See ``DependencyValues/projectCacheDirectory(for:)``.
///
/// Contains the project's build output (see ``ProjectLayout``) and its server's files.
struct ProjectCache: Sendable {
    /// Describes the project that a cache belongs to.
    struct Info: Codable, Equatable {
        var project: String
        var lastUsed: Date
    }

    /// How long to keep the cache of a project that isn't being used.
    static let unusedLifetime: TimeInterval = 30 * day
    /// How long to keep the cache of a project that no longer exists.
    ///
    /// This isn't zero because the project might come back, e.g. if it's on an external drive.
    static let orphanLifetime: TimeInterval = 7 * day
    private static let day: TimeInterval = 24 * 60 * 60
    /// Caches are renamed to this, followed by a UUID, before they're deleted.
    private static let trashPrefix = ".deleted-"

    let directory: URL

    init(project: URL) {
        self.init(directory: d.projectCacheDirectory(for: project))
    }

    private init(directory: URL) {
        self.directory = directory
    }

    var infoURL: URL { directory.appending(path: "project.json") }
    /// Shared by everyone who's using the cache, and exclusive to anyone deleting it.
    var lockURL: URL { directory.appending(path: "build.lock") }

    var info: Info? {
        try? JSONDecoder().decode(Info.self, from: Data(contentsOf: infoURL))
    }

    func write(_ info: Info) throws {
        try JSONEncoder().encode(info).write(to: infoURL, options: .atomic)
    }

    /// Deletes the cache. Returns `false` if there isn't one.
    func clean() throws -> Bool {
        guard directory.dirExists else { return false }
        guard try delete() else {
            throw Console.Error("Another xtool process is using this project. Try again once it exits.")
        }
        return true
    }

    /// Returns `false` if the cache is in use, or if `condition` is false once we know that it isn't.
    private func delete(if condition: () -> Bool = { true }) throws -> Bool {
        guard let buildLock = try FileDescriptor.tryLockingFile(at: lockURL, mode: .exclusive) else { return false }
        defer { try? buildLock.unlockAndClose() }
        let serverLockURL = ProjserverClient.lockURL(in: directory)
        guard let serverLock = try FileDescriptor.tryLockingFile(at: serverLockURL, mode: .exclusive) else { return false }
        defer { try? serverLock.unlockAndClose() }
        guard condition() else { return false }
        // Our locks stop applying once their files are gone. Move everything at once so that we don't delete
        // the files of someone who starts using the project after that.
        let trash = directory.deletingLastPathComponent()
            .appending(path: "\(Self.trashPrefix)\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: directory, to: trash)
        try FileManager.default.removeItem(at: trash)
        return true
    }
}

// MARK: Leases

extension ProjectCache {
    /// Prevents a project's cache from being deleted while it's in use.
    final class Lease: Sendable {
        private let cache: ProjectCache
        private let project: String
        private let lock: LockIsolated<FileDescriptor?>

        fileprivate init(cache: ProjectCache, project: String, lock: FileDescriptor) {
            self.cache = cache
            self.project = project
            self.lock = LockIsolated(lock)
        }

        deinit { release() }

        /// Idempotent.
        func release() {
            lock.withValue { lock in
                guard let descriptor = lock else { return }
                lock = nil
                // we may have had this for a long time
                try? cache.write(Info(project: project, lastUsed: Date()))
                try? descriptor.unlockAndClose()
            }
        }
    }

    /// Starts using the cache of the project in `project`, waiting for anyone who's deleting it.
    static func lease(project: URL) async throws -> Lease {
        let cache = ProjectCache(project: project)
        while true {
            if let lock = try FileDescriptor.tryLockingFile(at: cache.lockURL, mode: .shared) {
                let path = project.canonicalProjectDirectory.path
                let lease = Lease(cache: cache, project: path, lock: lock)
                try cache.write(Info(project: path, lastUsed: Date()))
                return lease
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}

// MARK: Garbage collection

extension ProjectCache {
    /// Deletes caches that haven't been used in a while, at most once a day.
    static func pruneIfNeeded(now: Date = Date()) {
        let root = d.projectCachesDirectory
        let marker = root.appending(path: ".last-pruned")
        if let last = modificationDate(of: marker), now.timeIntervalSince(last) < day { return }
        guard (try? Data().write(to: marker)) != nil else { return }
        prune(now: now)
    }

    static func prune(now: Date = Date()) {
        let directories = (try? FileManager.default.contentsOfDirectory(
            at: d.projectCachesDirectory, includingPropertiesForKeys: nil
        )) ?? []
        for directory in directories {
            // the rest are still worth deleting if one fails
            if directory.lastPathComponent.hasPrefix(trashPrefix) {
                // whoever was deleting this got interrupted
                try? FileManager.default.removeItem(at: directory)
            } else if !directory.lastPathComponent.hasPrefix(".") {
                try? ProjectCache(directory: directory).deleteIfExpired(now: now)
            }
        }
    }

    private func deleteIfExpired(now: Date) throws {
        // If the project has never been built, there's only a server's files.
        guard let lastUsed = info?.lastUsed ?? Self.modificationDate(of: directory),
              isExpired(lastUsed: lastUsed, now: now) else { return }
        // someone may use it before we get the locks
        _ = try delete { info.map { isExpired(lastUsed: $0.lastUsed, now: now) } ?? true }
    }

    private func isExpired(lastUsed: Date, now: Date) -> Bool {
        let projectExists = info.map { FileManager.default.fileExists(atPath: $0.project) } ?? false
        return now.timeIntervalSince(lastUsed) > (projectExists ? Self.unusedLifetime : Self.orphanLifetime)
    }

    private static func modificationDate(of url: URL) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }
}
