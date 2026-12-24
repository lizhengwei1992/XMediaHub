import AppKit
import SwiftUI
import XCTest
@testable import XMediaHub

/// Explicitly opt-in. Reads the user's current catalog and NAS face previews;
/// never assigns a name, merges a person, or starts any analysis. All windows
/// belong to this test process and remain offscreen without activating the app.
final class PeopleUIIntegrationTests: XCTestCase {
    @MainActor func testReadOnlyPeopleCardsReviewAndImages() async throws {
        guard ProcessInfo.processInfo.environment["XMH_PEOPLE_UI_ACCEPTANCE"] == "1" else {
            throw XCTSkip("Opt in after a real people batch is imported into the current catalog")
        }
        let artifacts = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".local/people-enrichment/ui-acceptance", isDirectory: true)
        try FileManager.default.createDirectory(at: artifacts, withIntermediateDirectories: true)
        let catalog = WorkbenchCatalog()
        await catalog.reload()
        let database = try XCTUnwrap(catalog.db, catalog.error ?? "Current catalog must load")
        let groups = try database.peopleGroups(isConfirmed: false, limit: 24)
        let chosen = try XCTUnwrap(groups.first { $0.sampleFaces.count >= 3 } ?? groups.first,
                                   "Import a real batch before opting into this test")
        let namesBefore = try database.namedPeople()
        let eventsBefore = try database.query("SELECT count(*) FROM people_review_events") { $0.integer(0) }.first
        for face in chosen.sampleFaces {
            let url = try XCTUnwrap(face.thumbnailURL)
            let image = await MediaSpaceImageCache.shared.image(at: url, maxPixel: 160)
            XCTAssertNotNil(image, "A real face preview must decode from NAS")
        }

        _ = NSApplication.shared
        let host = NSHostingView(rootView: WorkbenchPeopleView(catalog: catalog, inspect: { _ in
            XCTFail("This read-only test must not leave the people review")
        }).frame(width: 1080, height: 700).background(WorkspaceTheme.background)
            .foregroundStyle(WorkspaceTheme.text).tint(WorkbenchStyle.ice).environment(\.colorScheme, .dark))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1080, height: 700),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.transient, .ignoresCycle]
        host.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        // A sheet can make AppKit order its test parent; keep the test entirely
        // transparent and offscreen, without activating or moving the real app.
        window.alphaValue = 0
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet); sheet.orderOut(nil) }
            window.contentView = nil; window.close()
        }
        host.layoutSubtreeIfNeeded()
        let identifier = "people.group." + chosen.id
        let loaded = await until(timeout: 15) { Self.find(identifier, in: host) != nil }
        let pageSnapshot = try Self.capture(host, to: artifacts.appendingPathComponent("people-page.png"))
        try Self.writeAX(host, to: artifacts.appendingPathComponent("people-page-ax.txt"))
        var clickVerified = false
        let content: NSView
        if loaded, let button = Self.find(identifier, in: host) {
            XCTAssertTrue(Self.press(button), "Activate the actual production group card")
            let sheetReady = await until(timeout: 10) { window.attachedSheet?.contentView != nil }
            XCTAssertTrue(sheetReady, "The group card must open its production review sheet")
            let sheet = try XCTUnwrap(window.attachedSheet)
            sheet.alphaValue = 0
            content = try XCTUnwrap(sheet.contentView)
            clickVerified = sheetReady
        } else {
            // macOS can suppress the AX subtree of an unshown window. Render
            // the exact production review directly, and report the click as
            // unverified instead of treating a screenshot as interaction proof.
            let review = PeopleReviewSheet(catalog: catalog, group: chosen, people: namesBefore,
                                           didChange: { XCTFail("Read-only review must not mutate the catalog") },
                                           inspect: { _ in XCTFail("Do not navigate during read-only rendering") })
            let reviewHost = NSHostingView(rootView: review.frame(width: 940, height: 680)
                .foregroundStyle(WorkspaceTheme.text).tint(WorkbenchStyle.ice).environment(\.colorScheme, .dark))
            reviewHost.appearance = NSAppearance(named: .darkAqua)
            window.setContentSize(NSSize(width: 940, height: 680))
            window.contentView = reviewHost
            content = reviewHost
        }
        content.layoutSubtreeIfNeeded()
        let face = try XCTUnwrap(chosen.sampleFaces.first)
        let original = try XCTUnwrap(try database.asset(id: face.assetID))
        let originalImage = await MediaSpaceImageCache.shared.image(at: original.url, maxPixel: 1200, version: original.versionID)
        XCTAssertNotNil(originalImage, "The exact production image cache must decode the selected original")
        XCTAssertEqual(face.bbox.count, 4)
        XCTAssertTrue(face.bbox.allSatisfy { $0.isFinite && (0...1).contains($0) })
        // Tasks in the production review share the same cache entry, then lay
        // out the source image with its EXIF-corrected dimensions and locator.
        try await Task.sleep(for: .milliseconds(800))
        content.layoutSubtreeIfNeeded()
        let originalAX = Self.find("people.original", in: content)
        let originalReady = (originalAX.flatMap { Self.attribute($0, "accessibilityValue") } as? String)?.contains("原图已加载") == true
        if clickVerified { XCTAssertTrue(originalReady, "The selected face must load its original with a face locator") }
        let faceCount = Self.elements(in: content).filter { ((Self.attribute($0, "accessibilityIdentifier") as? String) ?? "").hasPrefix("people.face.") }.count
        let reviewSnapshot = try Self.capture(content, to: artifacts.appendingPathComponent("people-review.png"))
        XCTAssertTrue(pageSnapshot && reviewSnapshot, "The production page and review must render nonempty screenshots")
        try Self.writeAX(content, to: artifacts.appendingPathComponent("people-review-ax.txt"))
        XCTAssertEqual(try database.namedPeople(), namesBefore)
        XCTAssertEqual(try database.query("SELECT count(*) FROM people_review_events") { $0.integer(0) }.first, eventsBefore)
        print("PEOPLE_UI cards_accessible=\(loaded) card_click_verified=\(clickVerified) review_directly_hosted=\(!clickVerified) source_decoded=\(originalImage != nil) original_locator_accessible=\(originalReady) face_controls=\(faceCount) page_bitmap=\(pageSnapshot) review_bitmap=\(reviewSnapshot) human_labels_unchanged=true visible_desktop_verified=false")
    }

    @MainActor private static func attribute(_ object: NSObject, _ key: String) -> Any? {
        let selector = NSSelectorFromString(key)
        guard object.responds(to: selector) else { return nil }
        return object.perform(selector)?.takeUnretainedValue()
    }

    @MainActor private static func press(_ object: NSObject) -> Bool {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        guard object.responds(to: selector) else { return false }
        typealias Action = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(object.method(for: selector), to: Action.self)(object, selector)
    }

    @MainActor private static func elements(in root: Any) -> [NSObject] {
        var visited = Set<ObjectIdentifier>()
        var result: [NSObject] = []
        func walk(_ item: Any, depth: Int) {
            guard depth < 40, let accessible = item as? NSObject else { return }
            let key = ObjectIdentifier(accessible)
            guard visited.insert(key).inserted else { return }
            result.append(accessible)
            for child in attribute(accessible, "accessibilityChildren") as? [Any] ?? [] { walk(child, depth: depth + 1) }
        }
        walk(root, depth: 0)
        return result
    }

    @MainActor private static func find(_ id: String, in root: Any) -> NSObject? {
        elements(in: root).first { attribute($0, "accessibilityIdentifier") as? String == id }
    }

    @MainActor private static func writeAX(_ root: Any, to url: URL) throws {
        let description = elements(in: root).map {
            "\(attribute($0, "accessibilityRole") ?? "") | \(attribute($0, "accessibilityIdentifier") ?? "") | \(attribute($0, "accessibilityLabel") ?? "") | \(String(describing: attribute($0, "accessibilityValue")))"
        }.joined(separator: "\n")
        try description.write(to: url, atomically: true, encoding: .utf8)
    }

    @MainActor private static func capture(_ view: NSView, to url: URL) throws -> Bool {
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return false }
        try data.write(to: url, options: .atomic)
        return data.count > 5000
    }

    @MainActor private func until(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }
}
