import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import XMediaHub

final class MediaSpaceImageCacheTests: XCTestCase {
    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("space-cache-\(UUID().uuidString).png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8,
                                             bytesPerRow: 32 * 4, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.7, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    func testConcurrentConsumersShareDecodedCoverAndCache() async throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = MediaSpaceImageCache()
        let images = await withTaskGroup(of: CGImage?.self, returning: [CGImage].self) { group in
            for _ in 0..<16 { group.addTask { await cache.image(at: url, maxPixel: 80) } }
            var result: [CGImage] = []
            for await image in group { if let image { result.append(image) } }
            return result
        }
        XCTAssertEqual(images.count, 16)
        let first = try XCTUnwrap(images.first)
        XCTAssertTrue(images.allSatisfy { $0 === first })
        try FileManager.default.removeItem(at: url)
        let cached = await cache.image(at: url, maxPixel: 80)
        XCTAssertTrue(cached === first, "A visible map/card pair should not repeat the same NAS read.")
    }

    func testCancellationBeforeRequestDoesNotStartDecode() async throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = MediaSpaceImageCache()
        let task = Task { () -> CGImage? in
            while !Task.isCancelled { await Task.yield() }
            return await cache.image(at: url)
        }
        task.cancel()
        let image = await task.value
        XCTAssertNil(image)
    }
}
