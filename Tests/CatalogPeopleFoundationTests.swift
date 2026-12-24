import XCTest
@testable import XMediaHub

final class CatalogPeopleFoundationTests: XCTestCase {
    var root: URL!
    var db: CatalogDatabase!
    var alice: String!
    var bob: String!
    let versions = (0..<8).map { "foundation-v\($0)" }
    func vector(_ angle:Double,dimension:Int=512) -> [Double] { [cos(angle * .pi/180),sin(angle * .pi/180)] + Array(repeating:0,count:dimension-2) }
    func face(_ id:String,_ version:Int,_ angle:Double,cluster:String?=nil,dimension:Int=512) -> CatalogPeopleEnvelope.Face {
        .init(id:id,versionID:versions[version],bbox:[0.1,0.1,0.3,0.4],quality:0.9,preview:id+".jpg",embedding:vector(angle,dimension:dimension),clusterID:cluster)
    }
    override func setUpWithError() throws {
        root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        db=try CatalogDatabase(url:root.appendingPathComponent("catalog.sqlite"))
        let source=try db.addSource(root:root)
        for (index,version) in versions.enumerated() {
            let asset="foundation-a\(index)"
            try db.execute("INSERT INTO items VALUES(?,?,?,?,?,?,?,?,?,1,?)",[.text(asset),.text(source.id),.text("\(index).jpg"),.text(""),.text("\(index).jpg"),.text("image"),.text(version),.text("fixture"),.text("fixture"),.integer(Int64(index))])
            try db.execute("INSERT INTO versions(id,asset_id,bytes,modified_ms,digest) VALUES(?,?,12,10,'fixture')",[.text(version),.text(asset)])
            try db.execute("INSERT INTO item_terms(rowid,terms) SELECT rowid,filename FROM items WHERE id=?",[.text(asset)])
        }
        let legacy=CatalogPeopleEnvelope(format:"xmediahub.people.v1",libraryID:db.libraryID,runID:"legacy",recipe:"legacy-sface",previewRoot:root.path+"/old",processedVersionIDs:Array(versions.prefix(2)),faces:[face("a",0,0,cluster:"a",dimension:128),face("b",1,90,cluster:"b",dimension:128)],clusters:[.init(id:"a",minimumSimilarity:0.8),.init(id:"b",minimumSimilarity:0.8)])
        try db.ingestPeople(legacy)
        alice=try db.confirmPeopleGroup(groupID:"a",name:"家人甲")
        bob=try db.confirmPeopleGroup(groupID:"b",name:"家人乙")
    }
    override func tearDownWithError() throws { db=nil;try FileManager.default.removeItem(at:root) }
    func envelope(_ faces:[CatalogPeopleEnvelope.Face],matches:[CatalogPeopleRecognition.Match]=[],suggestions:[CatalogPeopleRecognition.Match]=[],fingerprint:String?=nil,run:String="foundation") throws -> CatalogPeopleFoundationEnvelope {
        .init(format:"xmediahub.people-foundation.v2",libraryID:db.libraryID,runID:run,galleryFingerprint:try fingerprint ?? db.peopleFoundationGallery().galleryFingerprint,model:.init(id:"antelope-test",dimension:512,weightsSHA256:String(repeating:"a",count:64),preprocessing:"original-align-v1"),previewRoot:root.path+"/new",processedVersionIDs:Array(Set(faces.map(\.versionID))).sorted(),faces:faces,clusters:Set(faces.compactMap(\.clusterID)).sorted().map{.init(id:$0,minimumSimilarity:0.6)},matches:matches,suggestions:suggestions,reviewFaceIDs:faces.filter{!["a","b"].contains($0.id)}.map(\.id),policy:.init(acceptSimilarity:0.8,suggestionSimilarity:0.5,minMargin:0.1),recognitionFaceIDs:faces.filter{$0.embedding != nil}.map(\.id))
    }
    func match(_ id:String,_ angle:Double,person:String?=nil) -> CatalogPeopleRecognition.Match {
        .init(faceID:id,personID:person ?? alice,similarity:cos(angle * .pi/180),margin:cos(angle * .pi/180)-sin(angle * .pi/180),referenceFaceIDs:[person == bob ? "b":"a"])
    }
    func testModelMigrationPreservesHumanAnchorsAndLegacyVectors() throws {
        let before=try db.peopleGallery()
        try db.ingestPeopleFoundation(envelope([face("a",0,0),face("b",1,90),face("q",2,5)],matches:[match("q",5)]))
        XCTAssertEqual(try db.peopleGallery().exemplars.map(\.embedding),before.exemplars.map(\.embedding))
        XCTAssertEqual(try db.peopleFoundationGallery().references.count,2)
        XCTAssertEqual(try db.peopleFoundationGallery().galleryFingerprint,try envelope([]).galleryFingerprint)
        XCTAssertEqual(try db.assetPeople(versionID:versions[2]).first?.id,alice)
        XCTAssertEqual(try db.search("家人甲 2.jpg").count,1)
        db=try CatalogDatabase(url:root.appendingPathComponent("catalog.sqlite"))
        XCTAssertEqual(try db.assetPeople(versionID:versions[2]).first?.id,alice)
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_reviews"){$0.integer(0)}.first,2)
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_embeddings"){$0.integer(0)}.first,3)
    }
    func testSuggestionConfirmReidentifiesPreviouslyScannedFaceWithoutInference() throws {
        try db.ingestPeopleFoundation(envelope([face("a",0,0),face("b",1,90),face("q",2,40,cluster:"uncertain"),face("r",3,42,cluster:"uncertain")],suggestions:[match("q",40),match("r",42)]))
        XCTAssertEqual(try db.peopleFaces(groupID:"uncertain",isConfirmed:false).first?.suggestedPersonID,alice)
        XCTAssertTrue(try db.assetPeople(versionID:versions[2]).isEmpty)
        _ = try db.confirmFaces(["q"],name:"",personID:alice)
        XCTAssertEqual(try db.peopleFoundationGallery().references.count,3,"Only explicitly selected face becomes reference")
        XCTAssertEqual(try db.assetPeople(versionID:versions[3]).first?.id,alice,"Earlier observed face rematches current reference gallery")
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_reviews WHERE face_id='r'"){$0.integer(0)}.first,0)
    }
    func testIgnoreIdentityPersistsAndFutureMatchesStayOutOfPendingAndProperties() throws {
        try db.ingestPeopleFoundation(envelope([face("a",0,0),face("b",1,90),face("q",2,5)],matches:[match("q",5)]))
        try db.ignorePerson(id:alice)
        XCTAssertEqual(try db.ignoredPeople().first?.id,alice)
        XCTAssertTrue(try db.assetPeople(versionID:versions[2]).isEmpty)
        XCTAssertTrue(try db.peopleGroups(isConfirmed:false).isEmpty)
        XCTAssertEqual(try db.peopleFoundationGallery().references.filter(\.ignored).count,1)
        db=try CatalogDatabase(url:root.appendingPathComponent("catalog.sqlite"))
        let future=try envelope([face("a",0,0),face("b",1,90),face("future",4,5)],matches:[match("future",5)],run:"future")
        try db.ingestPeopleFoundation(future)
        XCTAssertTrue(try db.assetPeople(versionID:versions[4]).isEmpty)
        XCTAssertTrue(try db.peopleGroups(isConfirmed:false).isEmpty)
        try db.restorePerson(id:alice)
        XCTAssertEqual(try db.assetPeople(versionID:versions[4]).first?.id,alice)
    }
    func testCorrectionRejectsOnlyOldIdentityAndManualAssetTagsNeverBecomeReferences() throws {
        try db.ingestPeopleFoundation(envelope([face("a",0,0),face("b",1,90),face("q",2,5)],matches:[match("q",5)]))
        try db.unassignFaces(["q"])
        XCTAssertTrue(try db.assetPeople(versionID:versions[2]).isEmpty)
        XCTAssertEqual(try db.peopleFoundationGallery().rejections.first?.personID,alice)
        _ = try db.confirmFaces(["q"],name:"",personID:bob)
        XCTAssertEqual(try db.assetPeople(versionID:versions[2]).first?.id,bob)
        let referenceCount=try db.peopleFoundationGallery().references.count
        let person=try db.ensureNamedPerson(name:"手动人物")
        try db.setAssetPerson(versionID:versions[7],personID:person.id,isPresent:true)
        XCTAssertEqual(try db.assetPeople(versionID:versions[7]).first?.id,person.id)
        XCTAssertEqual(try db.peopleFoundationGallery().references.count,referenceCount)
        XCTAssertEqual(try db.search("手动人物").count,1)
        XCTAssertEqual(try db.peopleGroups(isConfirmed:true).first(where:{$0.id==person.id})?.photoCount,1)
        try db.setAssetPerson(versionID:versions[2],personID:bob,isPresent:false)
        XCTAssertTrue(try db.assetPeople(versionID:versions[2]).isEmpty)
        try db.refreshPeopleRecognition()
        XCTAssertTrue(try db.assetPeople(versionID:versions[2]).isEmpty)
    }
    func testStaleFingerprintAndInvalidScoresRollbackAndOfflineReferencesSurvive() throws {
        let stale=try envelope([face("a",0,0),face("b",1,90),face("q",2,5)],matches:[match("q",5)])
        try db.renamePerson(id:alice,name:"新名字")
        XCTAssertThrowsError(try db.ingestPeopleFoundation(stale))
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_models"){$0.integer(0)}.first,0)
        let bad=CatalogPeopleRecognition.Match(faceID:"q",personID:alice,similarity:0.95,margin:0.9,referenceFaceIDs:["a"])
        XCTAssertThrowsError(try db.ingestPeopleFoundation(envelope([face("a",0,0),face("b",1,90),face("q",2,5)],matches:[bad])))
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_embeddings"){$0.integer(0)}.first,0)
        try db.execute("UPDATE items SET present=0 WHERE version_id=?",[.text(versions[0])])
        XCTAssertEqual(try db.peopleFoundationGallery().references.count,2)
    }
    func testEligibilityIsPreservedAndRevokedReferenceReturnsPriorMatchesToReview() throws {
        var input=try envelope([face("a",0,0),face("b",1,90),face("q",2,5),face("poor",3,2)],matches:[match("q",5)])
        input.recognitionFaceIDs=["a","b","q"]
        try db.ingestPeopleFoundation(input)
        try db.refreshPeopleRecognition()
        XCTAssertTrue(try db.assetPeople(versionID:versions[3]).isEmpty,"Quality rejected faces must not gain identities after local rematch")
        try db.unassignFaces(["a"])
        XCTAssertTrue(try db.assetPeople(versionID:versions[2]).isEmpty)
        XCTAssertTrue(try db.peopleGroups(isConfirmed:false).flatMap(\.sampleFaces).contains(where:{$0.id == "q"}),"Previously accepted face must remain discoverable if its reference is revoked")
    }
    func testSuggestedSingletonIsPrioritizedAndUnnamedIgnoreCanBeRestored() throws {
        try db.ingestPeopleFoundation(envelope([face("a",0,0),face("b",1,90),face("q",2,40,cluster:"single")],suggestions:[match("q",40)]))
        XCTAssertEqual(try db.peopleGroups(isConfirmed:false,includeSinglePending:false).count,1)
        XCTAssertEqual(try db.peopleStats().pendingMultiGroups,1)
        XCTAssertEqual(try db.peopleStats().pendingSingleFaces,0)
        let runsBefore=try db.query("SELECT count(*) FROM people_runs WHERE id LIKE 'local-identify-%'"){$0.integer(0)}.first ?? 0
        let ignored=try db.ignoreUnknownFaces(["q"])
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_runs WHERE id LIKE 'local-identify-%'"){$0.integer(0)}.first,runsBefore+1,"One ignore action needs one cached re-identification pass")
        XCTAssertEqual(try db.ignoredPeople().first?.id,ignored)
        XCTAssertTrue(try db.assetPeople(versionID:versions[2]).isEmpty)
        XCTAssertEqual(try db.ignoredPersonFaces(id:ignored).count,1)
        try db.restorePerson(id:ignored)
        XCTAssertEqual(try db.assetPeople(versionID:versions[2]).first?.id,ignored)
    }
    func testNestedTransactionsRollbackAtEachBoundary() throws {
        enum Failure: Error { case expected }
        try db.transaction {
            try db.execute("INSERT INTO people_entities VALUES('outer','outer',NULL,1)")
            XCTAssertThrowsError(try db.transaction {
                try db.execute("INSERT INTO people_entities VALUES('inner','inner',NULL,1)")
                throw Failure.expected
            })
            XCTAssertEqual(try db.query("SELECT count(*) FROM people_entities WHERE id='inner'"){$0.integer(0)}.first,0)
        }
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_entities WHERE id='outer'"){$0.integer(0)}.first,1)
        XCTAssertThrowsError(try db.transaction {
            try db.transaction { try db.execute("INSERT INTO people_entities VALUES('nested-commit','nested',NULL,1)") }
            throw Failure.expected
        })
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_entities WHERE id='nested-commit'"){$0.integer(0)}.first,0)
        XCTAssertEqual(try db.query("PRAGMA integrity_check"){$0.string(0)}.first,"ok")
    }

    func testExplicitCorrectionRecordsThePreviousHumanIdentity() throws {
        _ = try db.confirmFaces(["a"],name:"",personID:bob)
        let payload = try XCTUnwrap(try db.query("SELECT payload FROM people_review_events WHERE action=?",[.text("confirm-selected:"+bob)]){$0.string(0)}.last)
        let before = try JSONDecoder().decode([[String:String]].self,from:Data(payload.utf8))
        XCTAssertEqual(before.first?["personID"],alice)
        XCTAssertEqual(try db.confirmedPeople(versionID:versions[0]).first?.id,bob)
    }

    func testMergePreservesManualTagsAndRejectedIdentityWithTargetPrecedence() throws {
        try db.ingestPeopleFoundation(envelope([face("a",0,0),face("b",1,90),face("q",2,5)],matches:[match("q",5)]))
        try db.unassignFaces(["q"])
        try db.setAssetPerson(versionID:versions[6],personID:alice,isPresent:true)
        try db.setAssetPerson(versionID:versions[7],personID:alice,isPresent:true)
        try db.setAssetPerson(versionID:versions[7],personID:bob,isPresent:false)
        try db.mergePeople(sourceID:alice,into:bob)
        XCTAssertEqual(try db.assetPeople(versionID:versions[6]).map(\.id),[bob!])
        XCTAssertTrue(try db.assetPeople(versionID:versions[7]).isEmpty,"Destination's explicit removal takes precedence")
        XCTAssertTrue(try db.assetPeople(versionID:versions[2]).isEmpty,"Rejected identity must not return under merged name")
        XCTAssertEqual(try db.peopleFoundationGallery().rejections.first?.personID,bob)
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_asset_reviews WHERE person_id=?",[.text(alice)]){$0.integer(0)}.first,0)
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_rejections WHERE person_id=?",[.text(alice)]){$0.integer(0)}.first,0)
    }

}
