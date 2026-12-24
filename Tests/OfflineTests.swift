import XCTest
@testable import XMediaHub

private final class FixtureTransport: URLProtocol {
    static var disconnected = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if Self.disconnected {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let route = request.url!.path
        let status = route == "/health" ? 503 : 200
        let payload: String
        switch route {
        case "/catalog": payload = #"{"assets":[{"id":"a","name":"fixture.mp4","relative_path":"fixture.mp4","kind":"video","duration":10,"width":640,"height":480,"version":"v1"}]}"#
        case "/evidence": payload = #"{"items":[{"id":"e","asset_id":"a","asset_version":"v1","start":0,"end":5,"text":"海边散步","tags":[],"channel":"visual","model":"fixture"}],"jobs":[]}"#
        default: payload = #"{"error":"model unavailable"}"#
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type":"application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class OfflineTests: XCTestCase {
    @MainActor
    func testModelFailureDoesNotBlockLibraryAndWorkerFailureKeepsRecords() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory); FixtureTransport.disconnected = false }
        let config = HubConfig(apiURL: "http://127.0.0.1:1", token: "fixture-token", sourceRoot: "/Volumes/fixture-input", outputRoot: "/Volumes/fixture-output")
        try JSONEncoder().encode(config).write(to: directory.appendingPathComponent("config.json"))
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [FixtureTransport.self]
        FixtureTransport.disconnected = false
        let store = HubStore(supportDirectory: directory, sessionConfiguration: transport)
        await store.refresh()
        XCTAssertTrue(store.isOnline)
        XCTAssertFalse(store.modelAvailable)
        XCTAssertEqual(store.assets.count, 1)
        XCTAssertEqual(store.evidence.count, 1)
        store.toggleFavorite(store.assets[0])
        FixtureTransport.disconnected = true
        await store.refresh()
        XCTAssertFalse(store.isOnline)
        XCTAssertEqual(store.assets.count, 1)
        XCTAssertEqual(store.localSearch("海边").count, 1)
        XCTAssertTrue(store.favorites.contains("a"))
    }
}
