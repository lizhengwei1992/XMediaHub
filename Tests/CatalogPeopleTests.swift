import XCTest
@testable import XMediaHub

final class CatalogPeopleTests: XCTestCase {
    var directory: URL!
    var db: CatalogDatabase!
    let versions = ["version-a","version-b","version-c"]

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        db = try CatalogDatabase(url:directory.appendingPathComponent("catalog.sqlite"))
        let source = try db.addSource(root:directory)
        for (index,version) in versions.enumerated() {
            let id = "asset-\(index)"
            try db.execute("INSERT INTO items VALUES(?,?,?,?,?,?,?,?,?,1,?)",[.text(id),.text(source.id),.text("\(index).jpg"),.text(""),.text("\(index).jpg"),.text("image"),.text(version),.text("fixture"),.text("fixture"),.integer(Int64(index))])
            try db.execute("INSERT INTO versions(id,asset_id,bytes,modified_ms,digest) VALUES(?,?,12,10,'fixture')",[.text(version),.text(id)])
            try db.execute("INSERT INTO item_terms(rowid,terms) SELECT rowid,filename FROM items WHERE id=?",[.text(id)])
        }
    }
    override func tearDownWithError() throws { db=nil;try FileManager.default.removeItem(at:directory) }

    func face(_ id:String,_ version:String,_ cluster:String?) -> CatalogPeopleEnvelope.Face {
        .init(id:id,versionID:version,bbox:[0.1,0.2,0.2,0.3],quality:0.9,preview:id+".jpg",embedding:nil,clusterID:cluster)
    }
    func envelope(_ faces:[CatalogPeopleEnvelope.Face],run:String="run-1", batch:CatalogPeopleReviewBatch?=nil) -> CatalogPeopleEnvelope {
        .init(format:"xmediahub.people.v1",libraryID:db.libraryID,runID:run,recipe:"test",previewRoot:directory.appendingPathComponent("faces").path,
              processedVersionIDs:versions,faces:faces,clusters:Set(faces.compactMap(\.clusterID)).sorted().map { .init(id:$0,minimumSimilarity:0.7) },reviewBatch:batch)
    }

    var focusedBatch: CatalogPeopleReviewBatch {
        .init(title:"清晰人脸样本",selectedImages:versions.count,minFacePixels:256,method:"sface_fixed_anchor_centroid_v1")
    }

    func testFocusedBatchKeepsExistingNamesAndObservationsButLimitsPendingReview() throws {
        try db.ingestPeople(envelope([face("a",versions[0],"c1"),face("b",versions[1],"c1"),face("c",versions[2],"c2")]))
        let existing = try db.confirmPeopleGroup(groupID:"c2",name:"妈妈")
        let focused = envelope([face("a",versions[0],"c1")],run:"focus",batch:focusedBatch)
        try db.ingestPeople(focused)
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_faces WHERE active=1") {$0.integer(0)}.first,3)
        XCTAssertEqual(try db.peopleStats().detectedFaces,1)
        XCTAssertEqual(try db.peopleStats().pendingGroups,1)
        XCTAssertEqual(try db.peopleStats().reviewBatch,focusedBatch)
        XCTAssertEqual(try db.peopleFaces(groupID:"c1",isConfirmed:false).map(\.id),["a"])
        XCTAssertEqual(try db.peopleFaces(groupID:existing,isConfirmed:true).map(\.id),["c"])
        XCTAssertEqual(try db.search("妈妈").count,1)
        // Confirmation must not silently label the hidden old group member b.
        _ = try db.confirmPeopleGroup(groupID:"c1",name:"爸爸")
        XCTAssertTrue(try db.confirmedPeople(versionID:versions[1]).isEmpty)
        try db.ingestPeople(focused)
        db = try CatalogDatabase(url:directory.appendingPathComponent("catalog.sqlite"))
        XCTAssertEqual(try db.peopleStats().pendingGroups,0)
        XCTAssertEqual(try db.peopleStats().confirmedFaces,2)
        XCTAssertEqual(try db.peopleGroups(isConfirmed:true).count,2)
        XCTAssertEqual(try db.confirmedPeople(versionID:versions[0]).map(\.name),["爸爸"])
        XCTAssertEqual(try db.peopleReviewBatch(),focusedBatch)
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_review_batch_faces") {$0.integer(0)}.first,1)
    }

    func testEmptyAndReplacementFocusedBatchDoNotExposeOldNoise() throws {
        try db.ingestPeople(envelope([face("a",versions[0],"c1"),face("b",versions[1],"c2")]))
        try db.ingestPeople(envelope([],run:"empty",batch:focusedBatch))
        XCTAssertEqual(try db.peopleStats().pendingGroups,0)
        XCTAssertEqual(try db.peopleStats().detectedFaces,0)
        XCTAssertTrue(try db.peopleGroups().isEmpty)
        XCTAssertThrowsError(try db.confirmPeopleGroup(groupID:"c1",name:"隐藏样本"))
        try db.ingestPeople(envelope([face("b",versions[1],"c2")],run:"replacement",batch:focusedBatch))
        XCTAssertEqual(try db.peopleGroups(isConfirmed:false).map(\.id),["c2"])
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_review_batches WHERE active=1") {$0.integer(0)}.first,1)
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_faces WHERE active=1") {$0.integer(0)}.first,2)
        try db.ingestPeople(envelope([face("next-a",versions[0],"next"),face("next-b",versions[1],"next")],run:"full-again"))
        XCTAssertNil(try db.peopleReviewBatch())
        XCTAssertEqual(try db.peopleGroups(isConfirmed:false).first?.faceCount,2)
        XCTAssertEqual(try db.peopleGroups(isConfirmed:false).first?.id,"next")
    }

    func testFocusedReimportPreservesManualSplitAndName() throws {
        let data = envelope([face("a",versions[0],"same"),face("b",versions[1],"same")],run:"focus",batch:focusedBatch)
        try db.ingestPeople(data)
        try db.excludeFaces(["b"])
        _ = try db.confirmPeopleGroup(groupID:"same",name:"小朋友")
        try db.ingestPeople(data)
        XCTAssertEqual(try db.peopleFaces(groupID:"manual-single-b",isConfirmed:false).map(\.id),["b"])
        XCTAssertEqual(try db.confirmedPeople(versionID:versions[0]).map(\.name),["小朋友"])
        XCTAssertTrue(try db.confirmedPeople(versionID:versions[1]).isEmpty)
    }

    func testSingleSamplesCanBeHiddenWithoutHidingNamedPeople() throws {
        try db.ingestPeople(envelope([face("a",versions[0],"group"),face("b",versions[1],"group"),face("c",versions[2],"single")],
                                    run:"focused",batch:focusedBatch))
        XCTAssertEqual(try db.peopleStats().pendingMultiGroups,1)
        XCTAssertEqual(try db.peopleStats().pendingSingleFaces,1)
        XCTAssertEqual(try db.peopleGroups(isConfirmed:false,includeSinglePending:false).map(\.id),["group"])
        XCTAssertEqual(try db.peopleGroups(isConfirmed:false,includeSinglePending:false,limit:1,offset:1).count,0)
        XCTAssertEqual(try db.peopleGroups(isConfirmed:false).count,2)
        let person = try db.confirmPeopleGroup(groupID:"single",name:"单张已确认")
        XCTAssertEqual(try db.peopleStats().pendingSingleFaces,0)
        XCTAssertEqual(try db.peopleGroups(isConfirmed:true,includeSinglePending:false).map(\.id),[person])
        XCTAssertEqual(try db.peopleGroups(includeSinglePending:false).count,2)
    }

    func testFocusedBatchValidationIsAtomicAndLegacyEnvelopesStillDecode() throws {
        let legacy = envelope([face("a",versions[0],"c1")])
        let decoded = try JSONDecoder().decode(CatalogPeopleEnvelope.self,from:JSONEncoder().encode(legacy))
        XCTAssertNil(decoded.reviewBatch)
        try db.ingestPeople(legacy)
        try db.ingestPeople(envelope([face("a",versions[0],"c1")],run:"good",batch:focusedBatch))
        XCTAssertThrowsError(try db.ingestPeople(envelope([face("x",versions[1],"bad"),face("y",versions[1],"bad")],run:"bad",batch:focusedBatch)))
        let invalid = CatalogPeopleReviewBatch(title:"错误数量",selectedImages:1000,minFacePixels:256,method:"test")
        XCTAssertThrowsError(try db.ingestPeople(envelope([],run:"bad-count",batch:invalid)))
        XCTAssertEqual(try db.query("SELECT run_id FROM people_review_batches WHERE active=1") {$0.string(0)}.first,"good")
        XCTAssertEqual(try db.peopleStats().detectedFaces,1)
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_runs") {$0.integer(0)}.first,2)
    }

    func testHumanNamesAndCorrectionsSurviveReclusteringAndReopening() throws {
        let original = [face("a",versions[0],"c1"),face("b",versions[1],"c1"),face("c",versions[2],"c2")]
        try db.ingestPeople(envelope(original))
        XCTAssertEqual(try db.peopleStats().processedImages,3)
        XCTAssertEqual(try db.peopleGroups(isConfirmed:false).count,2)
        let person = try db.confirmPeopleGroup(groupID:"c1",name:"小明")
        XCTAssertEqual(try db.confirmedPeople(versionID:versions[0]).map(\.name),["小明"])
        XCTAssertEqual(try db.search("小明").count,2)
        XCTAssertEqual(try db.search("小明 0.jpg").count,1)
        try db.excludeFaces(["b"])
        try db.ingestPeople(envelope([face("a",versions[0],"new"),face("b",versions[1],"new"),face("c",versions[2],"new")],run:"run-2"))
        XCTAssertEqual(try db.peopleStats().confirmedFaces,1)
        XCTAssertEqual(try db.peopleFaces(groupID:"manual-single-b",isConfirmed:false).map(\.id),["b"])
        try db.renamePerson(id:person,name:"明明")
        db = try CatalogDatabase(url:directory.appendingPathComponent("catalog.sqlite"))
        XCTAssertEqual(try db.confirmedPeople(versionID:versions[0]).map(\.name),["明明"])
        XCTAssertTrue(try db.search("小明").isEmpty)
        XCTAssertEqual(try db.search("明明").count,1)
        XCTAssertTrue(try db.confirmedPeople(versionID:versions[1]).isEmpty)
        XCTAssertEqual(try db.peopleGroups(isConfirmed:true).first?.faceCount,1)
    }

    func testRejectsSameImageClusterAndStaleBatchAtomically() throws {
        try db.ingestPeople(envelope([face("a",versions[0],"c1")]))
        XCTAssertThrowsError(try db.ingestPeople(envelope([face("x",versions[1],"bad"),face("y",versions[1],"bad")],run:"bad")))
        XCTAssertEqual(try db.peopleStats().detectedFaces,1)
        try db.execute("UPDATE items SET present=0 WHERE version_id=?",[.text(versions[2])])
        XCTAssertThrowsError(try db.ingestPeople(envelope([face("b",versions[1],"c2")],run:"stale")))
        XCTAssertEqual(try db.peopleStats().detectedFaces,1)
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_runs") { $0.integer(0) }.first,1)
    }

    func testMergeAndSplitKeepOriginalObservationsAndAuditTrail() throws {
        try db.ingestPeople(envelope([face("a",versions[0],"c1"),face("b",versions[1],"c1"),face("c",versions[2],"c2")]))
        let first=try db.confirmPeopleGroup(groupID:"c1",name:"爸爸")
        let second=try db.confirmPeopleGroup(groupID:"c2",name:"另一组")
        try db.mergePeople(sourceID:second,into:first)
        XCTAssertEqual(try db.peopleFaces(groupID:first,isConfirmed:true).count,3)
        XCTAssertEqual(try db.namedPeople().count,1)
        try db.unassignFaces(["c"])
        XCTAssertEqual(try db.peopleStats().confirmedFaces,2)
        XCTAssertEqual(try db.peopleStats().detectedFaces,3)
        XCTAssertEqual(try db.peopleStats().pendingGroups,1)
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_review_events") { $0.integer(0) }.first,4)
        XCTAssertThrowsError(try db.mergePeople(sourceID:first,into:second))
    }

    func testMultiFaceMembershipEvidenceUsesVersionTwoWithoutInventedGroupID() throws {
        let value = LibraryJSONValue.object(["memberships":.array([
            .object(["faceID":.string("face-a"),"clusterID":.string("candidate-a")]),
            .object(["faceID":.string("face-b"),"clusterID":.null])]),
            "method":.string("yunet_sface_complete_link"),"verified_identity":.bool(false)])
        let property = LibraryProperty(id:"multi-face",runID:"faces-v1",scopeID:"asset-0",field:"person.cluster_membership",
            fieldVersion:2,status:"present",evidenceKind:"inferred",value:value,text:"候选人脸归组，姓名由用户确认")
        try db.ingestEvidence([CatalogEvidence(versionID:versions[0],startMs:nil,endMs:nil,producer:"YuNet/SFace",recipeVersion:"test",property:property)],libraryID:db.libraryID)
        let plan = try XCTUnwrap(db.evidencePlan().fields.first { $0.field == "person.cluster_membership" })
        XCTAssertEqual(plan.fieldVersion,2)
        XCTAssertEqual(plan.versionsWithRecords,1)
        XCTAssertThrowsError(try LibraryPropertyRegistry.validate(LibraryProperty(id:"bad",runID:"run",scopeID:"scope",field:"person.cluster_membership",
            fieldVersion:2,status:"present",evidenceKind:"inferred",value:.object(["clusterID":.string("fake-set"),"method":.string("test")]),text:"")))
    }
}
