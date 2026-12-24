import XCTest
import Foundation
@testable import XMediaHub

final class EnrichmentSettingsTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("EnrichmentSettingsTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func example() throws -> EnrichmentSettings {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: project.appendingPathComponent("docs/config/enrichment-settings.example.json"))
        return try JSONDecoder().decode(EnrichmentSettings.self, from: data)
    }
    private func object(_ file: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }
    func testMissingSettingsReadDoesNotCreateFilesAndExecutionDefaultsOff() throws {
        let root = try directory(), file = root.appendingPathComponent("enrichment-settings.json")
        let document = try EnrichmentSettingsDocument(url: file)
        XCTAssertFalse(document.settings.runtime.executionEnabled)
        XCTAssertTrue(document.settings.sources.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        let minimal = try JSONDecoder().decode(EnrichmentSettings.self, from: Data(#"{"format":"xmediahub.enrichment-settings.v1"}"#.utf8))
        XCTAssertFalse(minimal.runtime.executionEnabled)
        XCTAssertEqual(minimal.runtime.gpuConcurrency, 1)
    }
    func testSharedExampleDecodesAndValidatesWithoutCredentialsOrMedia() throws {
        let value = try example()
        XCTAssertNoThrow(try value.normalized())
        XCTAssertFalse(value.runtime.executionEnabled)
        XCTAssertTrue(value.profiles.allSatisfy { !$0.allowMediaUpload })
        XCTAssertEqual(value.routes.vision, "local-vision")
        XCTAssertEqual(value.profiles.first { $0.id == "cloud-vision" }?.credentialEnv, "XMEDIAHUB_QWEN_API_KEY")
    }
    func testSourcesUseStableIDsAndAtomicLexicalOverlapChecks() throws {
        var value = EnrichmentSettings()
        XCTAssertEqual(try value.addSources(paths: ["/unmounted-unit-fixture/photos/./", "/unmounted-unit-fixture/photos"]), 1)
        let id = try XCTUnwrap(value.sources.first?.id)
        value.sources[0].name = "Renamed source"
        XCTAssertEqual(try value.addSources(paths: ["/unmounted-unit-fixture/photos"]), 1)
        XCTAssertEqual(value.sources[0].id, id)
        let before = value
        XCTAssertThrowsError(try value.addSources(paths: ["/different-unit-fixture", "/unmounted-unit-fixture/photos/child"]))
        XCTAssertEqual(value, before)
        XCTAssertThrowsError(try value.addSources(paths: ["/unmounted-unit-fixture"]))
        XCTAssertThrowsError(try value.addSources(paths: ["/"]))
        XCTAssertEqual(try EnrichmentSettings.path("/unmounted-unit-fixture/a/../b"), "/unmounted-unit-fixture/b")
    }
    func testWorkerMappingOverlapAndMissingRouteCapabilityAreRejected() throws {
        var value = try example()
        value.sources[1].workerRoot = "/mnt/media/photos/nested"
        XCTAssertThrowsError(try value.normalized())
        value = try example(); value.routes.embedding = "local-vision"
        XCTAssertThrowsError(try value.validate())
        value = try example(); value.runtime.gpuConcurrency = 2
        XCTAssertThrowsError(try value.validate())
    }
    func testSavePreservesNestedUnknownFieldsAndStableGroupIDsWithPrivatePermissions() throws {
        let file = try directory().appendingPathComponent("enrichment-settings.json")
        var value = try example()
        value.clustering.userGroups = [.init(id: "scene-fixture", kind: "scene", name: "Riding")]
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
        raw["futureTop"] = ["revision": 9]
        var sources = try XCTUnwrap(raw["sources"] as? [[String: Any]])
        sources[0]["futureSource"] = ["bookmarkOwner": "external-fixture"]; raw["sources"] = sources
        var profiles = try XCTUnwrap(raw["profiles"] as? [[String: Any]])
        profiles[0]["futureProfile"] = ["scheduler": "fixture"]; raw["profiles"] = profiles
        var routes = try XCTUnwrap(raw["routes"] as? [String: Any]); routes["futureRoute"] = ["adapter": "future"]; raw["routes"] = routes
        var runtime = try XCTUnwrap(raw["runtime"] as? [String: Any]); runtime["futureRuntime"] = 4; raw["runtime"] = runtime
        var clustering = try XCTUnwrap(raw["clustering"] as? [String: Any])
        var groups = try XCTUnwrap(clustering["userGroups"] as? [[String: Any]]); groups[0]["futureGroup"] = ["value": true]; clustering["userGroups"] = groups
        clustering["constraints"] = [["kind": "future-constraint", "payload": ["x": 1]]]; raw["clustering"] = clustering
        try JSONSerialization.data(withJSONObject: raw).write(to: file)
        var document = try EnrichmentSettingsDocument(url: file)
        var edited = document.settings
        edited.sources[0].name = "Renamed"; edited.sources[0].workerRoot = nil
        edited.profiles[0].model = "fixture-new-model"
        edited.routes.text = nil
        edited.clustering.userGroups[0].name = "Cycling"
        edited.clustering.userGroups[0].positiveTerms = [" bicycle ", "bicycle", "bike"]
        try document.save(edited)
        let result = try object(file)
        XCTAssertEqual((result["futureTop"] as? [String: Int])?["revision"], 9)
        XCTAssertEqual(((result["sources"] as? [[String: Any]])?[0]["futureSource"] as? [String: String])?["bookmarkOwner"], "external-fixture")
        XCTAssertNil((result["sources"] as? [[String: Any]])?[0]["workerRoot"])
        XCTAssertEqual(((result["profiles"] as? [[String: Any]])?[0]["futureProfile"] as? [String: String])?["scheduler"], "fixture")
        XCTAssertNotNil((result["routes"] as? [String: Any])?["futureRoute"])
        XCTAssertNil((result["routes"] as? [String: Any])?["text"])
        XCTAssertEqual((result["runtime"] as? [String: Any])?["futureRuntime"] as? Int, 4)
        let savedGroup = try XCTUnwrap(((result["clustering"] as? [String: Any])?["userGroups"] as? [[String: Any]])?.first)
        XCTAssertEqual(savedGroup["id"] as? String, "scene-fixture")
        XCTAssertNotNil(savedGroup["futureGroup"])
        XCTAssertEqual(savedGroup["positiveTerms"] as? [String], ["bicycle", "bike"])
        XCTAssertEqual(document.settings.clustering.constraints, edited.clustering.constraints)
        XCTAssertFalse(document.settings.runtime.executionEnabled)
        let permissions = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int)
        XCTAssertEqual(permissions & 0o777, 0o600)
        XCTAssertEqual(try EnrichmentSettingsDocument(url: file).settings, document.settings)
    }
    func testConcurrentSettingsChangeAndSymlinkWritesAreRejected() throws {
        let root = try directory(), file = root.appendingPathComponent("enrichment-settings.json")
        var first = try EnrichmentSettingsDocument(url: file)
        try first.save(example())
        var stale = try EnrichmentSettingsDocument(url: file)
        var updated = first.settings; updated.clustering.sceneSimilarity = 0.8
        try first.save(updated)
        let newer = try Data(contentsOf: file)
        XCTAssertThrowsError(try stale.save(stale.settings))
        XCTAssertEqual(try Data(contentsOf: file), newer)
        let link = root.appendingPathComponent("redirect.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try EnrichmentSettingsDocument(url: link))
        XCTAssertEqual(try Data(contentsOf: file), newer)
    }
    func testUnsafeProviderConfigurationNeverReplacesSavedSettings() throws {
        let file = try directory().appendingPathComponent("enrichment-settings.json")
        var doc = try EnrichmentSettingsDocument(url: file)
        try doc.save(example())
        let saved = try Data(contentsOf: file)
        for endpoint in ["http://localhost:8081/v1", "http://192.168.50.20:8081/v1", "http://127.0.0.1:8081/chat/completions", "http://token@127.0.0.1:8081/v1", "http://127.0.0.1:8081/v1?key=fixture"] {
            var edited = doc.settings; edited.profiles[0].endpoint = endpoint
            XCTAssertThrowsError(try doc.save(edited))
        }
        var edited = doc.settings; edited.profiles[1].credentialEnv = ""
        XCTAssertThrowsError(try doc.save(edited))
        edited = doc.settings; edited.profiles[1].credentialEnv = "sk-not-an-environment-variable"
        XCTAssertThrowsError(try doc.save(edited))
        edited = doc.settings; edited.profiles[0].endpoint = "http://[::1]:8081/v1"
        XCTAssertNoThrow(try edited.validate())
        XCTAssertEqual(try Data(contentsOf: file), saved)
    }
    @MainActor
    func testRemovingProfileClearsOnlyItsRoutesAndGroupsRemainDefinitions() throws {
        let model = EnrichmentSettingsModel(url: try directory().appendingPathComponent("enrichment-settings.json"))
        model.load(); model.value = try example()
        model.value.clustering.userGroups = [.init(id: "person-fixture", kind: "person", name: "Family alias")]
        model.removeProfile("local-vision")
        XCTAssertNil(model.value.routes.vision)
        XCTAssertEqual(model.value.routes.text, "cloud-vision")
        model.save()
        XCTAssertNil(model.error)
        XCTAssertFalse(model.value.runtime.executionEnabled)
        XCTAssertEqual(model.value.clustering.userGroups[0].id, "person-fixture")
    }
}
