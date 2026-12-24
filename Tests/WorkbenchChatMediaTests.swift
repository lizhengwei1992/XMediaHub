import XCTest
@testable import XMediaHub

final class WorkbenchChatMediaTests: XCTestCase {
    private func asset(version: String = "v1", kind: String = "video", duration: Double? = 37) -> CatalogAsset {
        CatalogAsset(id: "a", versionID: version, sourceID: "s", sourceName: "test", relativePath: "test.mov",
                     filename: "test.mov", url: URL(fileURLWithPath: "/test.mov"), kind: kind, duration: duration,
                     capturedAt: nil, byteSize: 1, modifiedAtMS: 1, sampleDigest: "fixture", width: nil, height: nil,
                     thumbnailURL: nil, latitude: nil, longitude: nil, captureDay: nil)
    }

    func testOrderAndMatchingStayInSyncWithSession() {
        let item = asset()
        let hit = WorkbenchMatch(id: "hit", assetID: item.id, versionID: item.versionID, text: "骑车",
                                 field: "visual.description", startMs: 1200, endMs: 5200)
        var session = WorkbenchSession()
        func selection(_ matches: [WorkbenchMatch]?) -> WorkbenchResultSelection {
            WorkbenchResultSelection(asset: item, matches: matches, clips: session.clips)
        }

        session.addClip(asset(version: "older"), startMs: 1200, endMs: 5200)
        XCTAssertNil(selection([hit]).number)
        session.addClip(item, startMs: 1200, endMs: 4200)
        XCTAssertNil(selection([hit]).number)
        XCTAssertEqual(selection(nil).selectedIntervals, 1)
        session.addClip(item, startMs: 1200, endMs: 5200)
        XCTAssertEqual(selection([hit]).number, 3)
        session.clips.swapAt(0, 2)
        XCTAssertEqual(selection([hit]).number, 1)
        XCTAssertNil(selection(nil).number)
        session.addClip(item, startMs: nil, endMs: nil)
        XCTAssertEqual(selection(nil).number, 4)
        session.clips.removeFirst()
        XCTAssertNil(selection([hit]).number)
        XCTAssertEqual(selection(nil).number, 3)
    }

    func testCaptionsSeparateOriginalAndProductionIntervals() {
        let item = asset()
        let whole = WorkbenchClip(asset: item, startMs: nil, endMs: nil)
        XCTAssertEqual(WorkbenchResultSelection.caption(for: whole, creating: false), "整段 · 00:37")
        XCTAssertEqual(WorkbenchResultSelection.caption(for: whole, creating: true), "默认 00:00–00:06")
        let short = WorkbenchClip(asset: asset(duration: 2.5), startMs: nil, endMs: nil)
        XCTAssertEqual(WorkbenchResultSelection.caption(for: short, creating: true), "默认 00:00–00:02.500")
        let interval = WorkbenchClip(asset: item, startMs: 14550, endMs: 19712)
        for creating in [false, true] {
            XCTAssertEqual(WorkbenchResultSelection.caption(for: interval, creating: creating), "00:14.550–00:19.712")
        }
        let photo = WorkbenchClip(asset: asset(kind: "image", duration: nil), startMs: nil, endMs: nil)
        XCTAssertEqual(WorkbenchResultSelection.caption(for: photo, creating: false), "照片")
    }
}
