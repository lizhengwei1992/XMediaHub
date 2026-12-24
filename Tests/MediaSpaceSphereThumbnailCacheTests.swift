import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import XMediaHub

final class MediaSpaceSphereThumbnailCacheTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SphereMicroCacheTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func writeCover(_ url: URL) throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 320, height: 240, bitsPerComponent: 8,
                                             bytesPerRow: 320 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.7, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 240))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    @MainActor
    private func fixture(root: URL, createdAt: String = "2026-12-03T00:00:00Z", cover: URL? = nil) async throws -> (MediaSpaceStore, MediaSpaceItem, URL) {
        let derived = root.appendingPathComponent("derived")
        try FileManager.default.createDirectory(at: derived, withIntermediateDirectories: true)
        let thumbnail = cover ?? derived.appendingPathComponent("cover.png")
        if cover == nil { try writeCover(thumbnail) }
        var item = MediaSpaceItem(id: "synthetic", sourceID: "source", relativePath: "original.heic", kind: "image",
                                  filename: "original.heic", byteSize: 1234, format: "HEIC", metadataStatus: "complete")
        item.thumbnailPath = thumbnail.path
        let manifest = MediaSpaceManifest(schemaVersion: 1, experimentID: "synthetic-offline-cache", createdAt: createdAt,
                                          sampleSeed: "fixture", requestedCount: 1, candidateCount: 1,
                                          roots: [.init(id: "source", label: "Synthetic source", macPath: root.path)],
                                          items: [item], thumbnailRoots: [derived.path])
        let file = root.appendingPathComponent("manifest-" + UUID().uuidString + ".json")
        try JSONEncoder().encode(manifest).write(to: file)
        let store = MediaSpaceStore(manifestURL: file, activeURL: root.appendingPathComponent("unused.json"), arguments: [])
        await store.load()
        XCTAssertNil(store.error)
        return (store, item, thumbnail)
    }

    @MainActor
    func testVerifiedCoverPersistsPrivatelyAndReopensWithoutSource() async throws {
        let root = try directory(), cacheRoot = root.appendingPathComponent("micro")
        let (store, item, sourceCover) = try await fixture(root: root)
        let cache = MediaSpaceSphereThumbnailCache(directory: cacheRoot)
        let first = await cache.image(for: item, store: store)
        XCTAssertEqual(first?.width, 128); XCTAssertEqual(first?.height, 96)
        let entries = try FileManager.default.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil)
        let file = try XCTUnwrap(entries.first(where: { $0.pathExtension == "png" }))
        XCTAssertEqual(file.deletingPathExtension().lastPathComponent.count, 64)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: cacheRoot.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        try FileManager.default.removeItem(at: sourceCover)
        let inaccessibleSource = await store.thumbnailURL(for: item)
        XCTAssertNil(inaccessibleSource)
        let reopened = MediaSpaceSphereThumbnailCache(directory: cacheRoot)
        let offline = await reopened.image(for: item, store: store)
        XCTAssertEqual(offline?.width, 128); XCTAssertEqual(offline?.height, 96)

        // A new projection generation cannot silently reuse an older cover.
        let (nextStore, nextItem, _) = try await fixture(root: root, createdAt: "2026-12-04T00:00:00Z", cover: sourceCover)
        let stale = await reopened.image(for: nextItem, store: nextStore)
        XCTAssertNil(stale)
    }

    func testMaintenanceExpiresAndBoundsOnlyOwnedRegularEntries() async throws {
        let root = try directory(), now = Date()
        let expired = root.appendingPathComponent(String(repeating: "a", count: 64) + ".png")
        let older = root.appendingPathComponent(String(repeating: "b", count: 64) + ".png")
        let newest = root.appendingPathComponent(String(repeating: "c", count: 64) + ".png")
        let foreign = root.appendingPathComponent("keep-me.png")
        for file in [expired, older, newest, foreign] { try Data(repeating: 1, count: 2048).write(to: file) }
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-31 * 86400)], ofItemAtPath: expired.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3600)], ofItemAtPath: older.path)
        let symlink = root.appendingPathComponent(String(repeating: "d", count: 64) + ".png")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: foreign)
        let cache = MediaSpaceSphereThumbnailCache(directory: root, maximumBytes: 2500)
        await cache.trimDiskCache(now: now)
        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: older.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newest.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreign.path))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: symlink.path), foreign.path)
    }

    @MainActor
    func testWriteThatCrossesBudgetIsEvictedWithoutLosingPreview() async throws {
        let root = try directory(), cacheRoot = root.appendingPathComponent("micro")
        let (store, item, _) = try await fixture(root: root)
        let cache = MediaSpaceSphereThumbnailCache(directory: cacheRoot, maximumBytes: 1)
        let image = await cache.image(for: item, store: store)
        XCTAssertEqual(image?.width, 128)
        let entries = try FileManager.default.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil)
        XCTAssertTrue(entries.isEmpty, "An entry over the budget must be removed before the write operation finishes.")
    }

    @MainActor
    func testPrecancelledRequestDoesNotCreateDiskCache() async throws {
        let root = try directory(), cacheRoot = root.appendingPathComponent("never-created")
        let (store, item, _) = try await fixture(root: root)
        let cache = MediaSpaceSphereThumbnailCache(directory: cacheRoot)
        let task = Task { () -> CGImage? in
            while !Task.isCancelled { await Task.yield() }
            return await cache.image(for: item, store: store)
        }
        task.cancel()
        let image = await task.value
        XCTAssertNil(image)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheRoot.path))
    }
}
