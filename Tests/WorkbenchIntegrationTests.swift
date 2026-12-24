import AVFoundation
import AVKit
import SwiftUI
import AppKit
import XCTest
@testable import XMediaHub

final class WorkbenchIntegrationTests: XCTestCase {
    private func temporary() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        return dir
    }
    @MainActor
    func testConversationScopeSnapshotsHistoryAndLibraryIsolation() async throws {
        let dir = try temporary()
        defer { try? FileManager.default.removeItem(at:dir) }
        let database = try CatalogDatabase(url:dir.appendingPathComponent("catalog.sqlite"))
        let media = dir.appendingPathComponent("photos")
        try FileManager.default.createDirectory(at:media,withIntermediateDirectories:true)
        for name in ["公园春景","秋天公园"] {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:32,pixelsHigh:24,bitsPerSample:8,
                samplesPerPixel:3,hasAlpha:false,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0))
            try XCTUnwrap(bitmap.representation(using:.png,properties:[:])).write(to:media.appendingPathComponent(name+".png"))
        }
        let src = try database.addSource(root:media)
        _ = try database.scan(sourceID:src.id,relativeFolder:"")
        let chat = WorkbenchChatStore(modelConfig:{nil})
        chat.bind(databaseURL:database.url)
        await chat.send("显示所有图片",database:database)
        let original = try XCTUnwrap(chat.active?.messages.last?.assets)
        XCTAssertEqual(original.count,2)
        await chat.send("只留春景",database:database)
        XCTAssertEqual(chat.active?.messages.last?.assets?.count,1)
        XCTAssertEqual(chat.active?.messages[1].assets?.count,2)
        await chat.send("找小朋友骑车",database:database)
        XCTAssertEqual(chat.active?.messages.last?.assets?.count,0)
        XCTAssertTrue(chat.active?.messages.last?.text.contains("证据") == true)
        chat.attach(original[0]); chat.draft(true)
        let id = try XCTUnwrap(chat.activeID)
        let restored = WorkbenchChatStore(modelConfig:{nil})
        restored.bind(databaseURL:database.url)
        XCTAssertFalse(restored.hasMessages)
        restored.open(id)
        XCTAssertTrue(restored.active?.creationDraft == true)
        XCTAssertEqual(restored.active?.clips.first?.asset.versionID,original[0].versionID)
        restored.bind(databaseURL:dir.appendingPathComponent("other.sqlite"))
        XCTAssertTrue(restored.sessions.isEmpty)
    }
    func testExplicitProviderBoundaryAndOfflineRouting() {
        XCTAssertNil(WorkbenchModelConfig.validEndpoint("http://example.com/v1"))
        XCTAssertNil(WorkbenchModelConfig.validEndpoint("https://bob:pw@example.com/v1"))
        XCTAssertNotNil(WorkbenchModelConfig.validEndpoint("http://127.0.0.1:8081/v1/chat/completions"))
        XCTAssertEqual(WorkbenchIntent.local("用刚才第二段做一集英语").ordinal,2)
        XCTAssertEqual(WorkbenchIntent.local("当前素材库的情况").tool,.library_stats)
    }
    @MainActor func testSelectedRealFoldersReadOnlyPlaybackAndCachedPhotos() async throws {
        guard let file = ProcessInfo.processInfo.environment["XMH_VERIFY_WORKBENCH_CATALOG"] else { throw XCTSkip("需要本机的双源抽样资料库") }
        let db = try CatalogDatabase(url:URL(fileURLWithPath:file))
        let counts = try db.counts()
        XCTAssertGreaterThan(counts.images,0); XCTAssertGreaterThan(counts.videos,0)
        let rows = try db.sample()
        XCTAssertEqual(rows.count,min(counts.total,1000))
        for asset in rows {
            XCTAssertTrue(asset.matchesCurrentFile())
            let url = try XCTUnwrap(asset.thumbnailURL)
            XCTAssertNotNil(CGImageSourceCreateWithURL(url as CFURL,nil))
            XCTAssertNoThrow(try db.evidence(asset:asset))
        }
        let video = try XCTUnwrap(rows.first(where:{$0.kind == "video"}))
        let asset = AVURLAsset(url:video.url)
        let duration = try await asset.load(.duration).seconds
        XCTAssertGreaterThan(duration,1)
        let generator = AVAssetImageGenerator(asset:asset)
        generator.maximumSize=CGSize(width:320,height:320)
        let frame = try await generator.image(at:CMTime(seconds:1,preferredTimescale:600))
        XCTAssertGreaterThan(frame.image.width,0)
        let host = NSHostingView(rootView:NativeMediaPlayer(url:video.url,assetID:video.id,
            request:PlaybackRequest(assetID:video.id,seconds:1,endSeconds:3),onTimeUpdate:{ _ in }))
        let window = NSWindow(contentRect:NSRect(x:-10000,y:-10000,width:320,height:180),styleMask:.borderless,backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        func findPlayer(_ view:NSView) -> AVPlayer? {
            if let v = view as? AVPlayerView { return v.player }
            for child in view.subviews { if let p = findPlayer(child) { return p } }
            return nil
        }
        let deadline = Date().addingTimeInterval(12)
        var observed = false
        while Date() < deadline && !observed {
            if let player = findPlayer(host), player.currentItem?.status == .readyToPlay,
               player.currentTime().seconds > 1.25, player.currentTime().seconds < 3.5 {
                observed = true
            } else { try await Task.sleep(for:.milliseconds(40)) }
        }
        XCTAssertTrue(observed, "生产播放器应从真实 NAS 视频指定区间播放并推进时钟")
        print("WORKBENCH_SAMPLE images=\(counts.images) videos=\(counts.videos) covers=\(rows.count) verified_video_frame=\(frame.image.width)x\(frame.image.height)")
    }
    func testConfiguredTextModelReadOnlyStatsRoute() async throws {
        guard ProcessInfo.processInfo.environment["XMH_VERIFY_TEXT_ROUTER"] == "1" else { throw XCTSkip("按需验证已配置的文本模型") }
        let config = try XCTUnwrap(WorkbenchModelConfig.load())
        let route = try await WorkbenchRouter.plan("请统计当前资料库的照片和视频各有多少",prior:[],config:config)
        XCTAssertEqual(route.tool,.library_stats)
    }
}
