import XCTest
@testable import XMediaHub

final class CatalogVoicePeopleTests: XCTestCase {
    func testVoiceIdentityReusesPersonWithoutInventingFaceEvidence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("catalog.sqlite")
        var database = try CatalogDatabase(url: path)
        let child = try database.ensureNamedPerson(name: " 示例人物 ")
        XCTAssertEqual(child.name, "示例人物")
        XCTAssertEqual(try database.ensureNamedPerson(name: "示例人物"), child)
        XCTAssertEqual(try database.namedPeople(), [child])
        XCTAssertEqual(try database.query("SELECT count(*) FROM people_faces") { $0.integer(0) }.first, 0)
        XCTAssertThrowsError(try database.ensureNamedPerson(name: "\n"))
        XCTAssertThrowsError(try database.ensureNamedPerson(name: "无\u{0000}效"))
        database = try CatalogDatabase(url: path)
        XCTAssertEqual(try database.namedPeople(), [child])
        try database.renamePerson(id: child.id, name: "示例人物（改名）")
        XCTAssertEqual(try database.ensureNamedPerson(name: "示例人物（改名）").id, child.id)
        let second = try database.ensureNamedPerson(name: "示例人物")
        try database.mergePeople(sourceID: child.id, into: second.id)
        XCTAssertEqual(try database.canonicalPerson(id: child.id), second)
        XCTAssertNil(try database.canonicalPerson(id: "missing"))
    }
}
