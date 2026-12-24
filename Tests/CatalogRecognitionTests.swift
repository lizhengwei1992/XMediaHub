import XCTest
@testable import XMediaHub

final class CatalogRecognitionTests: XCTestCase {
    var directory: URL!
    var db: CatalogDatabase!
    var person: String!
    let versions = (0..<7).map { "recognition-version-\($0)" }
    func vector(_ degrees: Double) -> [Double] {
        [cos(degrees * .pi / 180),sin(degrees * .pi / 180)] + Array(repeating:0,count:126)
    }
    func face(_ id: String, _ index: Int, _ degrees: Double, cluster: String? = nil) -> CatalogPeopleEnvelope.Face {
        .init(id:id,versionID:versions[index],bbox:[0.1,0.2,0.3,0.4],quality:0.95,preview:id+".jpg",embedding:vector(degrees),clusterID:cluster)
    }
    func envelope(_ faces: [CatalogPeopleEnvelope.Face], run: String, processed: [String]? = nil,
                  gallery: CatalogPeopleGallery? = nil, matches: [CatalogPeopleRecognition.Match] = []) -> CatalogPeopleEnvelope {
        let selected = processed ?? Array(Set(faces.map(\.versionID))).sorted()
        return .init(format:"xmediahub.people.v1",libraryID:db.libraryID,runID:run,recipe:"recipe-sface",previewRoot:directory.path+"/previews",
                     processedVersionIDs:selected,faces:faces,clusters:Set(faces.compactMap(\.clusterID)).sorted().map { .init(id:$0,minimumSimilarity:0.8) },
                     reviewBatch:gallery.map { _ in .init(title:"识别批次",selectedImages:selected.count,minFacePixels:256,method:"test-recognition") },
                     recognition:gallery.map { .init(galleryFingerprint:$0.galleryFingerprint,method:"test-recognition",matches:matches) })
    }
    func match(_ faceID: String = "c", refs: [String] = ["a0","a1"], similarity: Double = cos(5 * .pi / 180), margin: Double = 0.8) -> CatalogPeopleRecognition.Match {
        .init(faceID:faceID,personID:person,similarity:similarity,margin:margin,referenceFaceIDs:refs)
    }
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
        try db.ingestPeople(envelope([face("a0",0,0,cluster:"a"),face("a1",1,10,cluster:"a"),face("b",2,90,cluster:"b")],run:"initial"))
        person = try db.confirmPeopleGroup(groupID:"a",name:"家人甲")
        _ = try db.confirmPeopleGroup(groupID:"b",name:"家人乙")
    }
    override func tearDownWithError() throws { db=nil; try FileManager.default.removeItem(at:directory) }

    func testAutomaticAssociationsNeverBecomeHumanGalleryAndPersistAcrossRestart() throws {
        let gallery = try db.peopleGallery()
        XCTAssertEqual(gallery.exemplars.count,3)
        XCTAssertEqual(Set(gallery.visitedVersionIDs),Set(versions.prefix(3)))
        let batch = envelope([face("c",3,5),face("unknown",4,170,cluster:"unknown")],run:"recognize-1",gallery:gallery,matches:[match()])
        try db.ingestPeople(batch)
        try db.ingestPeople(batch)
        db = try CatalogDatabase(url:directory.appendingPathComponent("catalog.sqlite"))
        XCTAssertEqual(try db.peopleGallery().exemplars.count,3)
        XCTAssertEqual(try db.peopleGallery().galleryFingerprint,gallery.galleryFingerprint)
        XCTAssertEqual(Set(try db.peopleGallery().visitedVersionIDs),Set(versions.prefix(5)))
        XCTAssertTrue(try db.confirmedPeople(versionID:versions[3]).isEmpty)
        XCTAssertEqual(try db.assetPeople(versionID:versions[3]),[CatalogAssetPerson(id:person,name:"家人甲",isAutomatic:true)])
        XCTAssertEqual(try db.peopleStats().automaticFaces,1)
        XCTAssertEqual(try db.peopleStats().confirmedFaces,3)
        XCTAssertEqual(try db.peopleGroups(isConfirmed:true).first(where:{$0.id==person})?.automaticFaceCount,1)
        XCTAssertEqual(try db.peopleFaces(groupID:person,isConfirmed:true).first(where:{$0.id=="c"})?.isAutomatic,true)
        XCTAssertEqual(try db.peopleGroups(isConfirmed:false).map(\.id),["unknown"])
        XCTAssertEqual(try db.search("家人甲").count,3)
        XCTAssertEqual(try db.search("家人甲 3.jpg").count,1)
        try db.confirmAutomaticFaces(["c"])
        XCTAssertEqual(try db.peopleGallery().exemplars.count,4)
        XCTAssertEqual(try db.confirmedPeople(versionID:versions[3]).map(\.id),[person])
    }

    func testStaleGalleryAndInvalidMatchesRollBackAtomically() throws {
        let gallery = try db.peopleGallery()
        let valid = envelope([face("c",3,5)],run:"r",gallery:gallery,matches:[match()])
        try db.renamePerson(id:person,name:"改名")
        XCTAssertThrowsError(try db.ingestPeople(valid))
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_runs"){$0.integer(0)}.first,1)
        let fresh = try db.peopleGallery()
        for bad in [match(refs:["a0"]),match(refs:["b"]),match(similarity:0.7),match(margin:1.9)] {
            XCTAssertThrowsError(try db.ingestPeople(envelope([face("c",3,5)],run:"bad",gallery:fresh,matches:[bad])))
        }
        let duplicates = envelope([face("c",3,5),face("d",3,5)],run:"same-photo",gallery:fresh,matches:[match(),match("d")])
        XCTAssertThrowsError(try db.ingestPeople(duplicates))
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_matches"){$0.integer(0)}.first,0)
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_faces"){$0.integer(0)}.first,3)
    }

    func testIgnoreIsReversibleAndDoesNotEraseHumanLabelOrLeakToSearch() throws {
        let gallery = try db.peopleGallery()
        try db.ingestPeople(envelope([face("c",3,5),face("u",4,170,cluster:"u")],run:"r",gallery:gallery,matches:[match()]))
        try db.ignoreFaces(["c"])
        XCTAssertTrue(try db.assetPeople(versionID:versions[3]).isEmpty)
        XCTAssertTrue(try db.search("家人甲 3.jpg").isEmpty)
        XCTAssertEqual(try db.peopleStats().ignoredFaces,1)
        XCTAssertEqual(try db.ignoredPeopleFaces().map(\.id),["c"])
        try db.restoreIgnoredFaces(["c"])
        XCTAssertEqual(try db.assetPeople(versionID:versions[3]).first?.id,person)
        try db.ignorePeopleGroup(groupID:"u",isConfirmed:false)
        XCTAssertTrue(try db.peopleGroups(isConfirmed:false).isEmpty)
        try db.ignoreFaces(["a0"])
        XCTAssertTrue(try db.confirmedPeople(versionID:versions[0]).isEmpty)
        XCTAssertTrue(try db.assetPeople(versionID:versions[3]).isEmpty,"Ignoring a reference invalidates its derived machine assignment")
        XCTAssertTrue(try db.search("家人甲 3.jpg").isEmpty)
        XCTAssertEqual(try db.query("SELECT count(*) FROM people_reviews WHERE person_id IS NOT NULL"){$0.integer(0)}.first,3)
        XCTAssertEqual(try db.peopleGallery().exemplars.count,2)
        db = try CatalogDatabase(url:directory.appendingPathComponent("catalog.sqlite"))
        XCTAssertEqual(Set(try db.ignoredPeopleFaces().map(\.id)),Set(["a0","u"]))
        try db.restoreIgnoredFaces(["a0","u"])
        XCTAssertEqual(try db.confirmedPeople(versionID:versions[0]).first?.id,person)
        XCTAssertEqual(try db.assetPeople(versionID:versions[3]).first?.id,person)
    }

    func testHumanRejectionPreventsRematchingAndBatchesAccumulatePending() throws {
        let gallery = try db.peopleGallery()
        try db.ingestPeople(envelope([face("c",3,5),face("u",4,170,cluster:"u")],run:"r1",gallery:gallery,matches:[match()]))
        try db.unassignFaces(["c"])
        XCTAssertTrue(try db.assetPeople(versionID:versions[3]).isEmpty)
        let next = try db.peopleGallery()
        XCTAssertTrue(next.excludedFaceIDs.contains("c"))
        XCTAssertThrowsError(try db.ingestPeople(envelope([face("c",3,5)],run:"rejected",gallery:next,matches:[match()])))
        try db.ingestPeople(envelope([face("v",5,175,cluster:"v")],run:"r2",gallery:next))
        let pending = try db.peopleGroups(isConfirmed:false)
        XCTAssertEqual(Set(pending.flatMap(\.sampleFaces).map(\.id)),Set(["c","u","v"]))
        XCTAssertEqual(try db.peopleStats().detectedFaces,1,"Current batch count stays distinct from accumulated pending")
        XCTAssertEqual(try db.peopleStats().pendingGroups,3)
    }

    func testSeedNoFaceImagesRemainVisitedAndMergeMaintainsAssignments() throws {
        var seed = envelope([],run:"empty-seed",processed:[versions[5],versions[6]])
        seed.reviewBatch = .init(title:"抽样",selectedImages:2,minFacePixels:256,method:"seed")
        try db.ingestPeople(seed)
        XCTAssertTrue(Set(try db.peopleGallery().visitedVersionIDs).isSuperset(of:[versions[5],versions[6]]))
        let gallery = try db.peopleGallery()
        try db.ingestPeople(envelope([face("c",3,5)],run:"r",gallery:gallery,matches:[match()]))
        let other = try XCTUnwrap(try db.namedPeople().first(where:{$0.id != person})?.id)
        try db.mergePeople(sourceID:person,into:other)
        XCTAssertEqual(try db.assetPeople(versionID:versions[3]).first?.id,other)
        XCTAssertEqual(Set(try db.peopleGallery().exemplars.map(\.personID)),Set([other]))
    }
}
