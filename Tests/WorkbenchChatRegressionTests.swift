import XCTest
@testable import XMediaHub

final class WorkbenchChatRegressionTests: XCTestCase {
    private var root: URL!
    private var database: CatalogDatabase!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        database = try CatalogDatabase(url: root.appendingPathComponent("catalog.sqlite"))
        let source = try database.addSource(root: root)
        try database.execute("""
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<502)
            INSERT INTO items(id,source_id,path,folder,filename,kind,version_id,signature,generation,present,sample_key)
            SELECT printf('%04d',i),?,printf('%04d.mov',i),'',printf('%04d.mov',i),
                   CASE WHEN i=502 THEN 'image' ELSE 'video' END,printf('v%d',i),'fixture','fixture',1,i FROM n
            """, [.text(source.id)])
        try database.execute("""
            INSERT INTO versions(id,asset_id,bytes,modified_ms,digest,duration,capture_day)
            SELECT version_id,id,1,1,'fixture',20,CASE WHEN id='0501' THEN '2025-05-17' END FROM items
            """)
        try database.execute("""
            INSERT INTO item_terms(rowid,terms)
            SELECT i.rowid,i.path || ' ' || coalesce(v.capture_day,'') FROM items i JOIN versions v ON v.id=i.version_id
            """)
    }

    override func tearDownWithError() throws {
        database = nil
        try FileManager.default.removeItem(at: root)
    }

    @MainActor private func makeChat() -> WorkbenchChatStore {
        let chat = WorkbenchChatStore(modelConfig: { nil })
        chat.bind(databaseURL: database.url)
        return chat
    }

    private func addDescription(_ version: String, start: Int? = nil, status: String = "present",
                                text: String = "河边骑车") throws {
        let evidence = CatalogEvidence(versionID: version, startMs: start, endMs: start.map { $0 + 800 },
            producer: "fixture", recipeVersion: "test", property: LibraryProperty(id: UUID().uuidString,
            runID: "run", scopeID: start == nil ? "whole" : "part", field: "visual.description", fieldVersion: 1,
            status: status, evidenceKind: "inferred", value: .string(text), text: text))
        try database.ingestEvidence([evidence], libraryID: database.libraryID)
    }

    @MainActor
    func testRelatedPhotoSearchRequiresEveryConceptAndKeepsLiteralMatchesFirst() async throws {
        try database.execute("UPDATE items SET kind='image' WHERE id IN ('0001','0002','0003')")
        try addDescription("v1", text: "海边出现了一辆红色的单车，远处是夕阳。")
        try addDescription("v2", text: "路边有一辆红色单车。")
        try addDescription("v3", text: "海边的夕阳。")
        try addDescription("v4", start: 10, text: "夕阳与单车。")
        try addDescription("v502", text: "日落和自行车")
        let chat = makeChat()
        await chat.send("找日落和自行车的照片", database: database)
        let message = try XCTUnwrap(chat.active?.messages.last)
        XCTAssertEqual(message.assets?.map(\.versionID), ["v502", "v1"])
        XCTAssertEqual(message.matches?.map(\.versionID), ["v502", "v1"])
        XCTAssertTrue(try XCTUnwrap(message.matches).allSatisfy { $0.field == "visual.description" })
        await chat.send("只看红色自行车", database: database)
        XCTAssertEqual(chat.active?.messages.last?.assets?.map(\.versionID), ["v1"])
        await chat.send("只看冰川", database: database)
        await chat.send("只看日落", database: database)
        XCTAssertEqual(chat.active?.messages.last?.assets?.count, 0)
    }

    func testRelatedPhotoSearchKeepsMeaningAndLimitsAfterFiltering() throws {
        try database.execute("UPDATE items SET kind='image'")
        try addDescription("v1", text: "小朋友骑着单车")
        try addDescription("v2", text: "女孩和夕阳")
        try addDescription("v502", text: "孩子骑单车，身后是夕阳。")
        let hits = try database.relatedPhotoHits(text: "小朋友和日落", limit: 1, within: nil)
        XCTAssertEqual(hits.map(\.asset.versionID), ["v502"])
        XCTAssertTrue(try database.relatedPhotoHits(text: "小朋友和日落", limit: 5, within: ["v1","v2"]).isEmpty)
        for query in ["男孩和日落", "没有单车的日落", "单车或晚霞", "日落2026.jpg", "单车/日落"] {
            XCTAssertTrue(try database.relatedPhotoHits(text: query, limit: 5, within: nil).isEmpty, query)
        }
    }

    @MainActor
    func testPhotoCoverageExplainsMissingAndMatchedEvidenceWithoutRepeatingOnFollowUp() async throws {
        let chat = makeChat()
        await chat.send("找骑车的照片", database: database)
        var reply = try XCTUnwrap(chat.active?.messages.last)
        XCTAssertEqual(reply.assets?.count, 0)
        XCTAssertTrue(reply.text.contains("全库 1 张照片中，0 张已有画面描述"))
        XCTAssertTrue(reply.text.contains("素材库 → 选目录 → 补充画面描述"))
        try addDescription("v502", status: "uncertain")
        await chat.send("找骑车的照片", database: database)
        reply = try XCTUnwrap(chat.active?.messages.last)
        XCTAssertEqual(reply.assets?.map(\.versionID), ["v502"])
        XCTAssertTrue(reply.text.contains("全库 1 张照片中，1 张已有画面描述"))
        XCTAssertFalse(reply.text.contains("补充画面描述"))
        await chat.send("只看河边", database: database)
        XCTAssertFalse(try XCTUnwrap(chat.active?.messages.last).text.contains("全库"))
    }

    @MainActor
    func testNoPhotoPromptForMetadataAudioVideosOrEmptyPhotoLibrary() async throws {
        let chat = makeChat()
        for request in ["显示所有照片", "找 2025-05-17", "找 0001.mov", "找骑车的视频", "找录音"] {
            await chat.send(request, database: database)
            let reply = try XCTUnwrap(chat.active?.messages.last)
            XCTAssertFalse(reply.text.contains("画面描述"), request)
        }
        try database.execute("UPDATE items SET present=0 WHERE kind='image'")
        await chat.send("找骑车", database: database)
        XCTAssertFalse(try XCTUnwrap(chat.active?.messages.last).text.contains("画面描述"))
    }

    @MainActor
    func testStatsSeparatePhotoCoverageAndDistinctVideoIntervals() async throws {
        try addDescription("v502", status: "uncertain")
        try addDescription("v1", start: 400)
        try addDescription("v1", start: 1600)
        let chat = makeChat()
        await chat.send("资料库里有多少照片和视频", database: database)
        let text = try XCTUnwrap(chat.active?.messages.last).text
        XCTAssertTrue(text.contains("1 张照片、501 段视频"))
        XCTAssertTrue(text.contains("1 张照片已有画面描述"))
        XCTAssertTrue(text.contains("1 段视频已有画面描述"))
        XCTAssertTrue(text.contains("仅覆盖部分区间"))
    }

    @MainActor
    func testFollowUpScopesBeforeLimitAndKeepsIntervalWhenFilteringDate() async throws {
        let batch = (1...501).map { number in
            CatalogEvidence(versionID: "v\(number)", startMs: 800, endMs: 1800, producer: "fixture",
                recipeVersion: "test", property: LibraryProperty(id: "e\(number)", runID: "run", scopeID: "part",
                field: "visual.description", fieldVersion: 1, status: "present", evidenceKind: "inferred",
                value: .string("河边骑车"), text: "河边骑车"))
        }
        try database.ingestEvidence(batch, libraryID: database.libraryID)
        let chat = makeChat()
        await chat.send("显示所有视频", database: database)
        XCTAssertEqual(chat.active?.messages.last?.assets?.count, 500)
        XCTAssertTrue(chat.active?.messages.last?.text.contains("最多") == true)
        await chat.send("找0501", database: database)
        await chat.send("其中只保留骑车", database: database)
        XCTAssertEqual(chat.active?.messages.last?.assets?.map(\.versionID), ["v501"])
        XCTAssertEqual(chat.active?.messages.last?.matches?.first?.startMs, 800)
        await chat.send("只看2025-05-17", database: database)
        XCTAssertEqual(chat.active?.messages.last?.assets?.map(\.versionID), ["v501"])
        XCTAssertEqual(chat.active?.messages.last?.matches?.first?.endMs, 1800)
        await chat.send("只看图片", database: database)
        XCTAssertEqual(chat.active?.messages.last?.assets?.count, 0)
        await chat.send("其中只留视频", database: database)
        XCTAssertEqual(chat.active?.messages.last?.assets?.count, 0)
    }

    @MainActor
    func testDraftDoesNotConsumeSearchOrLoseSelectionsOnBadOrdinals() async throws {
        let chat = makeChat()
        chat.input = "显示所有视频"
        chat.draft(true)
        XCTAssertEqual(chat.input, "显示所有视频")
        await chat.send(chat.input, database: database)
        XCTAssertEqual(chat.input, "")
        XCTAssertEqual(chat.active?.messages.last?.assets?.count, 500)
        await chat.send("用第一段做一集", database: database)
        await chat.send("用第二段做一集", database: database)
        await chat.send("用第二段做一集", database: database)
        XCTAssertEqual(chat.active?.clips.count, 2)
        let requestID = chat.active?.requestID
        await chat.send("显示所有照片", database: database)
        await chat.send("用第1个制作", database: database)
        XCTAssertTrue(chat.active?.messages.last?.text.contains("图片") == true)
        await chat.send("用第2个制作", database: database)
        XCTAssertTrue(chat.active?.messages.last?.text.contains("序号") == true)
        XCTAssertEqual(chat.active?.clips.count, 2)
        XCTAssertEqual(chat.active?.requestID, requestID)
        let creation = CreationStore(archive: .init(directory: root.appendingPathComponent("archive")), connectionLoader: { nil })
        await chat.submit(database: database, creation: creation)
        XCTAssertTrue(chat.active?.messages.last?.text.contains("配置制作节点") == true)
        XCTAssertTrue(chat.active?.messages.compactMap(\.requestID).isEmpty == true)
        XCTAssertEqual(chat.active?.clips.count, 2)
    }

    @MainActor
    func testLibrarySwitchClearsOldDraftAndRestoresSessionDraft() async throws {
        let chat = makeChat()
        await chat.send("只看视频",database: database)
        XCTAssertTrue(chat.active?.messages.last?.text.contains("还没有可筛选") == true)
        chat.input = "留在旧资料库"
        let id = try XCTUnwrap(chat.activeID)
        chat.bind(databaseURL: nil)
        XCTAssertTrue(chat.sessions.isEmpty)
        XCTAssertNil(chat.active)
        XCTAssertEqual(chat.input, "")
        chat.bind(databaseURL: root.appendingPathComponent("other.sqlite"))
        await chat.send("显示所有视频", database: database)
        XCTAssertTrue(chat.sessions.isEmpty)
        chat.bind(databaseURL: database.url)
        chat.open(id)
        XCTAssertEqual(chat.input, "留在旧资料库")
    }

    func testOfflineRouterHandlesMixedKindsAndSpecificCounts() {
        XCTAssertNil(WorkbenchIntent.local("显示所有照片和视频").kind)
        XCTAssertEqual(WorkbenchIntent.local("显示所有照片和视频").text, "")
        XCTAssertEqual(WorkbenchIntent.local("公园有多少张照片？").text, "公园")
        XCTAssertEqual(WorkbenchIntent.local("有多少张图片？").tool, .library_stats)
        XCTAssertEqual(WorkbenchIntent.local("请统计当前资料库的照片和视频各有多少").tool, .library_stats)
        XCTAssertEqual(WorkbenchIntent.local("素材库里有几张照片？").tool, .library_stats)
        XCTAssertEqual(WorkbenchIntent.local("用第十二段制作").ordinal, 12)
    }

    func testRoundedEndpointAndMalformedSavedIntervals() throws {
        let asset = try XCTUnwrap(database.asset(id: "0001"))
        let rounded = WorkbenchClip(asset: asset, startMs: 1000, endMs: 2001)
        XCTAssertEqual(try WorkbenchChatStore.range(rounded, duration: 2.0008).1, 2000)
        XCTAssertThrowsError(try WorkbenchChatStore.range(rounded, duration: 1.89))
        let huge = WorkbenchClip(asset: asset, startMs: Int.max, endMs: nil)
        XCTAssertThrowsError(try WorkbenchChatStore.range(huge, duration: 3.0))
        XCTAssertThrowsError(try WorkbenchChatStore.range(rounded, duration: .infinity))
    }
}
