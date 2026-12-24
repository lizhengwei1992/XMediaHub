import Foundation
import CoreGraphics
import CryptoKit
import Darwin
import ImageIO
import UniformTypeIdentifiers

/// Disposable, device-local copies of verified derived covers. Original media
/// is never opened here. A manifest generation is part of every cache identity.
actor MediaSpaceSphereThumbnailCache {
    static let shared = MediaSpaceSphereThumbnailCache()
    private let directory: URL
    private let maximumBytes: Int64
    private let maximumAge: TimeInterval
    private let diskIO = LibraryMediaIO(maxConcurrentReads: 1)
    private let diskState = DiskState()
    private var lastMaintenance: Date?
    private static let maximumEntryBytes = 1024 * 1024

    /// Accessed only inside diskIO operations, whose concurrency is one. Actor
    /// reentrancy cannot race the byte accounting while a local write is pending.
    private final class DiskState: @unchecked Sendable {
        var initialized = false
        var sizes: [String: Int64] = [:]
        var total: Int64 = 0
        func replace(_ sizes: [String: Int64]) {
            self.sizes = sizes; total = sizes.values.reduce(0, +); initialized = true
        }
    }

    init(directory: URL = MediaSpaceSphereThumbnailCache.defaultDirectory,
         maximumBytes: Int64 = 64 * 1024 * 1024,
         maximumAge: TimeInterval = 30 * 24 * 60 * 60) {
        self.directory = directory
        self.maximumBytes = max(0, maximumBytes)
        self.maximumAge = max(0, maximumAge)
    }

    nonisolated static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("XmediaHub/MediaSpaceMicro/v1", isDirectory: true)
    }

    func image(for item: MediaSpaceItem, store: MediaSpaceStore) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let identity = await MainActor.run { () -> (MediaSpaceItem, String)? in
            guard let manifest = store.manifest,
                  let actual = manifest.items.first(where: { $0.id == item.id }),
                  let path = actual.thumbnailPath,
                  manifest.thumbnailRoots?.contains(where: { MediaSpacePaths.contains(path, root: $0) }) == true else { return nil }
            // JSON encoding is unambiguous even when identifiers contain separators.
            let parts = ["sphere-micro-v1-128-png", manifest.experimentID, manifest.createdAt,
                         path, actual.id, String(actual.byteSize)]
            guard let bytes = try? JSONEncoder().encode(parts) else { return nil }
            let key = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            return (actual, key)
        }
        guard !Task.isCancelled, let (actual, key) = identity else { return nil }
        let directory = self.directory
        let cacheFile = directory.appendingPathComponent(key + ".png")
        if lastMaintenance == nil || Date().timeIntervalSince(lastMaintenance!) >= 3600 {
            await trimDiskCache()
        }
        guard !Task.isCancelled else { return nil }
        let cached = await diskIO.read(timeout: 5) {
            Self.readLocal(cacheFile, directory: directory)
        }
        guard !Task.isCancelled else { return nil }
        if let cached { return cached }

        guard let verifiedURL = await store.thumbnailURL(for: actual), !Task.isCancelled,
              let decoded = await MediaSpaceImageCache.shared.image(at: verifiedURL, maxPixel: 128),
              !Task.isCancelled else { return nil }
        let maximumBytes = self.maximumBytes, maximumAge = self.maximumAge, state = diskState
        // Await only the small local write; the synchronous encode/filesystem work
        // runs on this cache's independent utility queue, never on the main actor.
        _ = await diskIO.read(timeout: 5) {
            guard Self.prepare(directory) else { return false }
            guard let byteCount = Self.writeLocal(decoded, to: cacheFile, directory: directory) else { return false }
            let previous = state.sizes.updateValue(byteCount, forKey: cacheFile.lastPathComponent) ?? 0
            state.total += byteCount - previous
            // Ordinary writes are O(1). Scan only on first maintenance, hourly
            // expiry maintenance, or when this write crosses the disk budget.
            if !state.initialized || state.total > maximumBytes {
                state.replace(Self.prune(directory, maximumBytes: maximumBytes, maximumAge: maximumAge, now: Date()))
            }
            return true
        }
        return Task.isCancelled ? nil : decoded
    }

    /// Exposed internally for deterministic maintenance tests; only this cache's
    /// hash-named regular files qualify, never sibling directories or foreign files.
    func trimDiskCache(now: Date = Date()) async {
        guard !Task.isCancelled else { return }
        lastMaintenance = now
        let directory = self.directory, maximumBytes = self.maximumBytes, maximumAge = self.maximumAge, state = diskState
        _ = await diskIO.read(timeout: 5) {
            guard Self.prepare(directory) else { return false }
            state.replace(Self.prune(directory, maximumBytes: maximumBytes, maximumAge: maximumAge, now: now))
            return true
        }
    }

    private nonisolated static func prepare(_ directory: URL) -> Bool {
        guard directory.isFileURL, directory.path != "/" else { return false }
        let fm = FileManager.default
        // Refuse symlinked ancestors before following them. This also keeps an
        // injected cache path from silently becoming a network-volume cache.
        var ancestor = URL(fileURLWithPath: "/", isDirectory: true)
        for component in directory.path.split(separator: "/") {
            guard component != ".", component != ".." else { return false }
            ancestor.appendPathComponent(String(component), isDirectory: true)
            if let attributes = try? fm.attributesOfItem(atPath: ancestor.path) {
                guard attributes[.type] as? FileAttributeType == .typeDirectory else { return false }
            } else {
                guard (try? ancestor.deletingLastPathComponent().resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true else { return false }
                do { try fm.createDirectory(at: ancestor, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
                catch { return false }
            }
        }
        guard (try? directory.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true else { return false }
        do { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path); return true }
        catch { return false }
    }

    private nonisolated static func readLocal(_ file: URL, directory: URL) -> CGImage? {
        guard prepare(directory) else { return nil }
        let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= maximumEntryBytes,
              let data = try? handle.read(upToCount: maximumEntryBytes + 1),
              data.count <= maximumEntryBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 128,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        // Last-use retention: frequently browsed covers remain useful offline.
        try? FileManager.default.setAttributes([.modificationDate: Date(), .posixPermissions: 0o600], ofItemAtPath: file.path)
        return image
    }

    private nonisolated static func writeLocal(_ image: CGImage, to target: URL, directory: URL) -> Int64? {
        guard image.width <= 128, image.height <= 128 else { return nil }
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes as CFMutableData, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination), bytes.length > 0, bytes.length <= maximumEntryBytes else { return nil }
        let temporary = directory.appendingPathComponent(".partial-" + UUID().uuidString)
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        do {
            try handle.write(contentsOf: bytes as Data)
            // rename is atomic within this private local directory. An existing
            // disposable entry can be replaced; no source file is ever targeted.
            return Darwin.rename(temporary.path, target.path) == 0 ? Int64(bytes.length) : nil
        } catch { return nil }
    }

    private nonisolated static func prune(_ directory: URL, maximumBytes: Int64, maximumAge: TimeInterval, now: Date) -> [String: Int64] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [:] }
        var retained: [(URL, Int64, Date)] = []
        for file in entries {
            let name = file.lastPathComponent
            let owned = name.range(of: "^[0-9a-f]{64}\\.png$", options: .regularExpression) != nil
            let partial = name.hasPrefix(".partial-") && UUID(uuidString: String(name.dropFirst(9))) != nil
            guard owned || partial,
                  let attributes = try? fm.attributesOfItem(atPath: file.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.int64Value,
                  let modified = attributes[.modificationDate] as? Date else { continue }
            if now.timeIntervalSince(modified) > maximumAge {
                do { try fm.removeItem(at: file); continue } catch { /* Count failed removals in the budget. */ }
            }
            retained.append((file, size, modified))
        }
        var total = retained.reduce(Int64(0)) { $0 + $1.1 }
        var sizes = Dictionary(uniqueKeysWithValues: retained.map { ($0.0.lastPathComponent, $0.1) })
        for entry in retained.sorted(by: { $0.2 < $1.2 }) where total > maximumBytes {
            do { try fm.removeItem(at: entry.0); total -= entry.1; sizes.removeValue(forKey: entry.0.lastPathComponent) }
            catch { continue }
        }
        return sizes
    }
}
