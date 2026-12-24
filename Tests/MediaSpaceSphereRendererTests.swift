import XCTest
import MetalKit
import simd
@testable import XMediaHub

final class MediaSpaceSphereRendererTests: XCTestCase {
    func testTextureRowsKeepTheImageUpright() throws {
        var pixels = [UInt8](repeating: 0, count: 128 * 128 * 4)
        for y in 0..<128 { for x in 0..<128 {
            let i = (y * 128 + x) * 4
            pixels[i + (y < 64 ? 0 : 2)] = 255
            pixels[i + 3] = 255
        } }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let source = try XCTUnwrap(CGImage(width: 128, height: 128, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: 512, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let result = try XCTUnwrap(MediaSpaceSphereRenderer.rgba(source))
        // The shader maps the top screen edge to v=0: row zero must stay red.
        XCTAssertEqual(result[0], 255)
        XCTAssertEqual(result[2], 0)
        XCTAssertEqual(result[(127 * 128) * 4], 0)
        XCTAssertEqual(result[(127 * 128) * 4 + 2], 255)
    }
    /// Swift compilation cannot validate inline Metal shaders. Creating all five
    /// pipelines on the actual GPU catches shader/layout/attachment failures.
    @MainActor
    func testMetalPipelinesAndSphericalMembership() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device is unavailable on this test host")
        }
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: 800, height: 500), device: device)
        view.isPaused = true
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        let renderer = try MediaSpaceSphereRenderer(device: device, view: view)
        func item(_ id: String, year: String?) -> MediaSpaceItem {
            var result = MediaSpaceItem(id: id, sourceID: "fixture", relativePath: id + ".jpg", kind: "image",
                                       filename: id + ".jpg", byteSize: 100, format: "JPEG", metadataStatus: "complete")
            if let year {
                result.captureTime = .init(raw: year, localDate: year + "-06-01", timezoneStatus: "unknown",
                                           sourceTag: "fixture", precision: "day")
            }
            return result
        }
        let rows = (0..<32).map { item("old-\($0)", year: "2022") } +
                   (0..<32).map { item("new-\($0)", year: "2026") } + [item("unknown", year: nil)]
        try renderer.setItems(rows, selectedID: nil)
        XCTAssertEqual(renderer.yearCount, 2)
        XCTAssertEqual(Set(renderer.points.map { $0.item.id }), Set(rows.dropLast().map(\.id)))
        let before = Dictionary(uniqueKeysWithValues: renderer.points.map { ($0.item.id, $0.position) })
        for year in ["2022", "2026"] {
            let positions = renderer.points.filter { $0.year == year }.map(\.position)
            XCTAssertGreaterThan(positions.map(\.z).max()!, 0.1)
            XCTAssertLessThan(positions.map(\.z).min()!, -0.1)
            let radii = positions.map { simd_length($0) }
            XCTAssertLessThan(radii.max()! - radii.min()!, 0.0001)
        }
        let early = renderer.points.first { $0.year == "2022" }!.position
        let late = renderer.points.first { $0.year == "2026" }!.position
        XCTAssertLessThan(simd_length(early), simd_length(late))
        try renderer.setItems(rows.reversed(), selectedID: "new-5")
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: renderer.points.map { ($0.item.id, $0.position) }), before)
        XCTAssertEqual(renderer.residentCount, 0, "Geometry creation must not access any media")
        // The home sphere includes undated assets. Replacing a member repeatedly
        // must not consume one more texture slice on every switch.
        var home = (0..<1000).map { item("home-\($0)", year: nil) }
        try renderer.setItems(home, selectedID: nil, homeSphere: true)
        XCTAssertEqual(renderer.points.map(\.item.id), home.map(\.id))
        let old = try XCTUnwrap(renderer.points.first)
        let fixed = renderer.points[1]
        for i in 0..<20 {
            for index in 0..<10 {
                home[index * 2] = item("replacement-\(i)-\(index)", year: nil)
            }
            try renderer.setItems(home, selectedID: nil, homeSphere: true)
            XCTAssertEqual(renderer.points.count, 1000)
            XCTAssertEqual(Set(renderer.points.map(\.slot)).count, 1000)
            XCTAssertEqual(renderer.points[1].slot, fixed.slot)
            XCTAssertEqual(renderer.points[1].position, fixed.position)
        }
        let bytes = Data(repeating: 0, count: 128*128*4)
        XCTAssertFalse(renderer.upload(bytes, for: old), "An expired sample cannot upload into a reused texture slot")
        XCTAssertTrue(renderer.upload(bytes, for: renderer.points[0]))

    }
}
