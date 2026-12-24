import XCTest
@testable import XMediaHub

final class LibrarySemanticQueryTests: XCTestCase {
    func testProviderShortSynonymsDoNotDiscardUsefulSpeechConcept() throws {
        let parsed = LibrarySemanticExpansion(concepts: [["妈妈", "母亲", "妈", "妈咪"]], channel: "audio")
        let value = try parsed.validated()
        XCTAssertEqual(value.concepts, [["妈妈", "母亲", "妈咪"]])
        XCTAssertEqual(value.channel, "audio")
        let matcher = LibraryTextMatcher(query: "说了妈妈", conceptGroups: value.concepts)
        XCTAssertGreaterThan(matcher.score("妈妈你看这里", channel: "audio"), 0)
        XCTAssertEqual(matcher.score("他在讲话", channel: "audio"), 0)
    }
    func testMalformedExpansionCannotDropAnEntireConstraint() {
        XCTAssertThrowsError(try LibrarySemanticExpansion(concepts: [["儿童"], ["在"]], channel: nil).validated())
        XCTAssertThrowsError(try LibrarySemanticExpansion(concepts: [["儿童"]], channel: "unknown").validated())
        XCTAssertThrowsError(try LibrarySemanticExpansion(concepts: [], channel: nil).validated())
    }
}
