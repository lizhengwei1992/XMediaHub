import Foundation
import CryptoKit
import Accelerate

struct CatalogPeopleFoundationGallery: Codable, Sendable {
    struct Person: Codable, Sendable { let id: String; let name: String; let ignored: Bool }
    struct Reference: Codable, Sendable {
        let faceID: String; let versionID: String; let bbox: [Double]
        let personID: String; let quality: Double; let ignored: Bool
    }
    struct Rejection: Codable, Sendable { let faceID: String; let personID: String }
    let format: String
    let libraryID: String
    let galleryFingerprint: String
    let references: [Reference]
    let people: [Person]
    let rejections: [Rejection]
    let excludedFaceIDs: [String]
}

struct CatalogPeopleFoundationEnvelope: Codable, Sendable {
    struct Model: Codable, Equatable, Sendable {
        let id: String; let dimension: Int; let weightsSHA256: String; let preprocessing: String
    }
    struct Policy: Codable, Equatable, Sendable {
        let acceptSimilarity: Double; let suggestionSimilarity: Double; let minMargin: Double
    }
    let format: String; let libraryID: String; let runID: String; let galleryFingerprint: String
    let model: Model; let previewRoot: String; let processedVersionIDs: [String]
    let faces: [CatalogPeopleEnvelope.Face]; let clusters: [CatalogPeopleEnvelope.Cluster]
    let matches: [CatalogPeopleRecognition.Match]; let suggestions: [CatalogPeopleRecognition.Match]
    let reviewFaceIDs: [String]; let policy: Policy
    var recognitionFaceIDs: [String]? = nil
}

extension CatalogDatabase {
    func createPeopleFoundationTables() throws {
        for sql in [
            "CREATE TABLE IF NOT EXISTS people_models(id TEXT PRIMARY KEY,metadata TEXT NOT NULL,policy TEXT NOT NULL,active INTEGER NOT NULL DEFAULT 0)",
            "CREATE TABLE IF NOT EXISTS people_embeddings(face_id TEXT NOT NULL REFERENCES people_faces,model_id TEXT NOT NULL REFERENCES people_models,vector TEXT NOT NULL,PRIMARY KEY(face_id,model_id))",
            "CREATE INDEX IF NOT EXISTS people_embeddings_model ON people_embeddings(model_id)",
            "CREATE TABLE IF NOT EXISTS people_model_faces(face_id TEXT NOT NULL REFERENCES people_faces,model_id TEXT NOT NULL REFERENCES people_models,recognition_eligible INTEGER NOT NULL,PRIMARY KEY(face_id,model_id))",
            "CREATE TABLE IF NOT EXISTS people_identity_ignores(person_id TEXT PRIMARY KEY REFERENCES people_entities,updated_at REAL NOT NULL)",
            "CREATE TABLE IF NOT EXISTS people_rejections(face_id TEXT NOT NULL REFERENCES people_faces,person_id TEXT NOT NULL REFERENCES people_entities,PRIMARY KEY(face_id,person_id))",
            "CREATE TABLE IF NOT EXISTS people_suggestions(face_id TEXT PRIMARY KEY REFERENCES people_faces,person_id TEXT NOT NULL REFERENCES people_entities,similarity REAL NOT NULL,margin REAL NOT NULL)",
            "CREATE TABLE IF NOT EXISTS people_asset_reviews(version_id TEXT NOT NULL REFERENCES versions,person_id TEXT NOT NULL REFERENCES people_entities,present INTEGER NOT NULL CHECK(present IN (0,1)),PRIMARY KEY(version_id,person_id))"
        ] { try execute(sql) }
        if try query("SELECT version FROM catalog_components WHERE name='people-foundation'",[],{$0.integer(0)}).first == 3 { return }
        try execute("DROP VIEW IF EXISTS people_effective_assignments")
        try execute("""
            CREATE VIEW people_effective_assignments AS
            SELECT f.id face_id,r.person_id,'human' origin,NULL similarity
            FROM people_faces f JOIN people_reviews r ON r.face_id=f.id
            JOIN people_entities p ON p.id=r.person_id AND p.merged_into IS NULL
            JOIN items i ON i.version_id=f.version_id JOIN sources s ON s.id=i.source_id
            WHERE f.active=1 AND i.present=1 AND s.enabled=1
              AND NOT EXISTS(SELECT 1 FROM people_ignored g WHERE g.face_id=f.id)
              AND NOT EXISTS(SELECT 1 FROM people_identity_ignores g WHERE g.person_id=p.id)
            UNION ALL
            SELECT f.id,m.person_id,'automatic',m.similarity
            FROM people_faces f JOIN people_matches m ON m.face_id=f.id
            JOIN people_entities p ON p.id=m.person_id AND p.merged_into IS NULL
            JOIN items i ON i.version_id=f.version_id JOIN sources s ON s.id=i.source_id
            WHERE f.active=1 AND i.present=1 AND s.enabled=1
              AND NOT EXISTS(SELECT 1 FROM people_reviews r WHERE r.face_id=f.id AND (r.person_id IS NOT NULL OR m.method NOT LIKE 'foundation-v2:%'))
              AND NOT EXISTS(SELECT 1 FROM people_ignored g WHERE g.face_id=f.id)
              AND NOT EXISTS(SELECT 1 FROM people_identity_ignores g WHERE g.person_id=p.id)
              AND NOT EXISTS(SELECT 1 FROM people_rejections r WHERE r.face_id=f.id AND r.person_id=p.id)
              AND (m.method NOT LIKE 'foundation-v2:%' OR EXISTS(SELECT 1 FROM people_models model WHERE model.active=1 AND m.method='foundation-v2:'||model.id))
              AND EXISTS(SELECT 1 FROM people_match_references x WHERE x.face_id=f.id)
              AND NOT EXISTS(
                SELECT 1 FROM people_match_references x LEFT JOIN people_faces rf ON rf.id=x.reference_face_id
                LEFT JOIN people_reviews rr ON rr.face_id=rf.id
                LEFT JOIN items ri ON ri.version_id=rf.version_id LEFT JOIN sources rs ON rs.id=ri.source_id
                WHERE x.face_id=f.id AND (rr.person_id IS NULL OR rr.person_id<>m.person_id
                  OR (m.method NOT LIKE 'foundation-v2:%' AND (rf.active<>1 OR coalesce(ri.present,0)<>1 OR coalesce(rs.enabled,0)<>1))
                  OR EXISTS(SELECT 1 FROM people_ignored g WHERE g.face_id=rf.id)))
            """)
        try execute("""
            CREATE VIEW IF NOT EXISTS people_asset_assignments AS
            SELECT f.version_id,a.person_id,min(a.origin='automatic') is_automatic
            FROM people_faces f JOIN people_effective_assignments a ON a.face_id=f.id
            WHERE NOT EXISTS(SELECT 1 FROM people_asset_reviews r WHERE r.version_id=f.version_id AND r.person_id=a.person_id)
            GROUP BY f.version_id,a.person_id
            UNION ALL
            SELECT r.version_id,r.person_id,0 FROM people_asset_reviews r
            JOIN people_entities p ON p.id=r.person_id AND p.merged_into IS NULL
            WHERE r.present=1 AND NOT EXISTS(SELECT 1 FROM people_identity_ignores g WHERE g.person_id=r.person_id)
            """)
        try execute("INSERT OR REPLACE INTO catalog_components VALUES('people-foundation',3)")
    }

    private func peopleJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return String(decoding:try encoder.encode(value),as:UTF8.self)
    }

    func peopleFoundationGallery() throws -> CatalogPeopleFoundationGallery {
        try transaction(readOnly:true) {
            let people = try query("SELECT p.id,p.name,g.person_id IS NOT NULL FROM people_entities p LEFT JOIN people_identity_ignores g ON g.person_id=p.id WHERE p.merged_into IS NULL ORDER BY p.id") {
                CatalogPeopleFoundationGallery.Person(id:$0.string(0),name:$0.string(1),ignored:$0.integer(2) != 0)
            }
            let refs = try query("""
                SELECT f.id,f.version_id,f.bbox,r.person_id,f.quality,g.person_id IS NOT NULL
                FROM people_faces f JOIN people_reviews r ON r.face_id=f.id
                JOIN people_entities p ON p.id=r.person_id AND p.merged_into IS NULL
                LEFT JOIN people_identity_ignores g ON g.person_id=p.id
                WHERE NOT EXISTS(SELECT 1 FROM people_ignored x WHERE x.face_id=f.id) ORDER BY f.id
                """) { row in
                    CatalogPeopleFoundationGallery.Reference(faceID:row.string(0),versionID:row.string(1),bbox:try JSONDecoder().decode([Double].self,from:Data(row.string(2).utf8)),personID:row.string(3),quality:row.double(4) ?? 0,ignored:row.integer(5) != 0)
                }
            let rejections = try query("SELECT face_id,person_id FROM people_rejections ORDER BY face_id,person_id") {
                CatalogPeopleFoundationGallery.Rejection(faceID:$0.string(0),personID:$0.string(1))
            }
            let excluded = try query("SELECT face_id FROM people_ignored ORDER BY face_id") { $0.string(0) }
            let reviews = try query("SELECT face_id,coalesce(person_id,''),coalesce(override_cluster,'') FROM people_reviews ORDER BY face_id") { [$0.string(0),$0.string(1),$0.string(2)] }
            let tags = try query("SELECT version_id,person_id,present FROM people_asset_reviews ORDER BY 1,2") { [$0.string(0),$0.string(1),String($0.integer(2))] }
            let data = try [peopleJSON(people),peopleJSON(refs),peopleJSON(rejections),peopleJSON(excluded),peopleJSON(reviews),peopleJSON(tags)].joined(separator:"\n")
            let hash = SHA256.hash(data:Data(data.utf8)).map { String(format:"%02x",$0) }.joined()
            return .init(format:"xmediahub.people-foundation-gallery.v2",libraryID:libraryID,galleryFingerprint:hash,references:refs,people:people,rejections:rejections,excludedFaceIDs:excluded)
        }
    }

    func ingestPeopleFoundation(_ input: CatalogPeopleFoundationEnvelope) throws {
        guard input.format == "xmediahub.people-foundation.v2",input.libraryID == libraryID,
              !input.runID.isEmpty,input.runID.count <= 240,!input.model.id.isEmpty,input.model.id.count <= 240,
              (64...4096).contains(input.model.dimension),input.model.weightsSHA256.count == 64,
              input.model.weightsSHA256.allSatisfy({$0.isHexDigit}),!input.model.preprocessing.isEmpty,
              (0.15...0.99).contains(input.policy.suggestionSimilarity),
              (input.policy.suggestionSimilarity...0.999).contains(input.policy.acceptSimilarity),
              (0.01...1).contains(input.policy.minMargin),input.faces.count <= 200_000,input.recognitionFaceIDs != nil,
              input.previewRoot.hasPrefix("/"),input.previewRoot != "/" else {
            throw LibraryDataError(message:"人物模型结果或识别策略无效。")
        }
        let processed = Set(input.processedVersionIDs), clusterIDs = Set(input.clusters.map(\.id))
        let byID = Dictionary(input.faces.map { ($0.id,$0) },uniquingKeysWith: { first,_ in first })
        guard processed.count == input.processedVersionIDs.count,byID.count == input.faces.count,
              clusterIDs.count == input.clusters.count,Set(input.reviewFaceIDs).count == input.reviewFaceIDs.count,
              input.reviewFaceIDs.allSatisfy({byID[$0] != nil}),
              Set(input.recognitionFaceIDs!).count == input.recognitionFaceIDs!.count,
              input.recognitionFaceIDs!.allSatisfy({byID[$0]?.embedding != nil}) else { throw LibraryDataError(message:"人物结果存在重复或缺失引用。") }
        for face in input.faces {
            guard !face.id.isEmpty,face.id.count <= 240,processed.contains(face.versionID),
                  face.bbox.count == 4,face.bbox.allSatisfy({$0.isFinite && (0...1).contains($0)}),
                  face.bbox[2] > 0,face.bbox[3] > 0,face.bbox[0]+face.bbox[2] <= 1.00001,face.bbox[1]+face.bbox[3] <= 1.00001,
                  face.quality.isFinite,(0...1).contains(face.quality),!face.preview.isEmpty,
                  !face.preview.hasPrefix("/"),Self.validRelative(face.preview),!face.preview.contains("\\"),
                  face.clusterID.map({clusterIDs.contains($0)}) ?? true else { throw LibraryDataError(message:"人脸定位、预览或分组无效。") }
            if let vector = face.embedding {
                guard vector.count == input.model.dimension,vector.allSatisfy(\.isFinite),(0.999...1.001).contains(vector.reduce(0){$0+$1*$1}) else { throw LibraryDataError(message:"模型特征维度或归一化无效。") }
            }
        }
        try transaction {
            let gallery = try peopleFoundationGallery()
            guard gallery.galleryFingerprint == input.galleryFingerprint else { throw LibraryDataError(message:"人物标注已更新，请重新比对后导入。") }
            let metadata = try peopleJSON(input.model)
            if let existing = try query("SELECT metadata FROM people_models WHERE id=?",[.text(input.model.id)],{$0.string(0)}).first {
                guard existing == metadata else { throw LibraryDataError(message:"模型 ID 已绑定另一份权重或预处理。") }
            }
            for version in processed {
                guard try query("SELECT i.id FROM items i JOIN sources s ON s.id=i.source_id WHERE i.version_id=? AND i.present=1 AND s.enabled=1 AND i.kind='image'",[.text(version)],{$0.string(0)}).first != nil else { throw LibraryDataError(message:"结果包含过期或未登记图片。") }
            }
            try execute("INSERT INTO people_models VALUES(?,?,?,0) ON CONFLICT(id) DO UPDATE SET policy=excluded.policy",[.text(input.model.id),.text(metadata),.text(try peopleJSON(input.policy))])
            if let old = try query("SELECT recipe FROM people_runs WHERE id=?",[.text(input.runID)],{$0.string(0)}).first,old != input.model.id { throw LibraryDataError(message:"任务 ID 已绑定其他模型。") }
            try execute("INSERT INTO people_runs VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET imported_at=excluded.imported_at",[.text(input.runID),.text(input.model.id),.real(Date().timeIntervalSince1970)])
            for cluster in input.clusters {
                guard !cluster.id.isEmpty,cluster.id.count <= 240,cluster.minimumSimilarity.map({$0.isFinite && (-1...1).contains($0)}) ?? true else { throw LibraryDataError(message:"分组参数无效。") }
                try execute("INSERT INTO people_candidates VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET run_id=excluded.run_id,minimum_similarity=excluded.minimum_similarity",[.text(cluster.id),.text(input.runID),cluster.minimumSimilarity.map(CatalogValue.real) ?? .null])
            }
            for version in processed {
                // Human anchors survive model changes even if a detector misses them.
                try execute("UPDATE people_faces SET active=0 WHERE version_id=? AND NOT EXISTS(SELECT 1 FROM people_reviews r WHERE r.face_id=people_faces.id)",[.text(version)])
                try execute("INSERT INTO people_processed VALUES(?,?) ON CONFLICT(version_id) DO UPDATE SET run_id=excluded.run_id",[.text(version),.text(input.runID)])
            }
            for face in input.faces {
                if let old = try query("SELECT version_id,bbox FROM people_faces WHERE id=?",[.text(face.id)],{($0.string(0),$0.string(1))}).first {
                    let box = try JSONDecoder().decode([Double].self,from:Data(old.1.utf8))
                    guard old.0 == face.versionID,box.count == 4,zip(box,face.bbox).allSatisfy({abs($0-$1)<0.00001}) else { throw LibraryDataError(message:"人脸锚点发生变化，拒绝迁移人工身份。") }
                    try execute("UPDATE people_faces SET active=1,cluster_id=?,preview=? WHERE id=?",[face.clusterID.map(CatalogValue.text) ?? .null,.text(input.previewRoot+"/"+face.preview),.text(face.id)])
                } else {
                    try execute("INSERT INTO people_faces VALUES(?,?,?,?,?,?,?,NULL,1)",[.text(face.id),.text(face.versionID),.text(input.runID),face.clusterID.map(CatalogValue.text) ?? .null,.text(try peopleJSON(face.bbox)),.real(face.quality),.text(input.previewRoot+"/"+face.preview)])
                }
                if let vector = face.embedding {
                    try execute("INSERT INTO people_embeddings VALUES(?,?,?) ON CONFLICT(face_id,model_id) DO UPDATE SET vector=excluded.vector",[.text(face.id),.text(input.model.id),.text(try peopleJSON(vector))])
                } else { try execute("DELETE FROM people_embeddings WHERE face_id=? AND model_id=?",[.text(face.id),.text(input.model.id)]) }
                try execute("INSERT INTO people_model_faces VALUES(?,?,?) ON CONFLICT(face_id,model_id) DO UPDATE SET recognition_eligible=excluded.recognition_eligible",[.text(face.id),.text(input.model.id),.integer(input.recognitionFaceIDs!.contains(face.id) ? 1 : 0)])
            }
            let vectors = try foundationVectors(modelID:input.model.id)
            let referencePeople = Dictionary(uniqueKeysWithValues:gallery.references.map { ($0.faceID,$0.personID) })
            let refs = gallery.references.filter { vectors[$0.faceID] != nil }
            let exclusions = Set(gallery.excludedFaceIDs)
            let rejected = Set(gallery.rejections.map { $0.faceID+"\u{0}"+$0.personID })
            var assigned = Set<String>()
            for (records,automatic) in [(input.matches,true),(input.suggestions,false)] {
                for match in records {
                    guard let face = byID[match.faceID],let vector = face.embedding,input.recognitionFaceIDs!.contains(face.id),
                          referencePeople[face.id] == nil,!exclusions.contains(face.id),
                          !rejected.contains(face.id+"\u{0}"+match.personID),assigned.insert(face.id).inserted,
                          match.similarity.isFinite,match.margin.isFinite,!match.referenceFaceIDs.isEmpty,
                          Set(match.referenceFaceIDs).count == match.referenceFaceIDs.count else { throw LibraryDataError(message:"人物关联存在无效或冲突引用。") }
                    let ranked = foundationRanking(vector:vector,refs:refs,vectors:vectors,rejected:rejected,faceID:face.id)
                    guard let best = ranked.first,best.personID == match.personID,
                          abs(best.score-match.similarity)<0.0001,abs(best.margin-match.margin)<0.0001,
                          best.score >= (automatic ? input.policy.acceptSimilarity : input.policy.suggestionSimilarity)-0.000001,
                          !automatic || best.margin >= input.policy.minMargin-0.000001,
                          match.referenceFaceIDs.allSatisfy({referencePeople[$0] == match.personID && vectors[$0] != nil}),
                          match.referenceFaceIDs.contains(where:{ abs(Self.faceCosine(vector,vectors[$0]!)-best.score)<0.0001 }) else { throw LibraryDataError(message:"人物匹配分数或参考证据不能复核。") }
                }
            }
            for face in input.faces {
                try execute("DELETE FROM people_match_references WHERE face_id=?",[.text(face.id)])
                try execute("DELETE FROM people_matches WHERE face_id=?",[.text(face.id)])
                try execute("DELETE FROM people_suggestions WHERE face_id=?",[.text(face.id)])
            }
            for match in input.matches { try saveFoundationMatch(match,runID:input.runID,modelID:input.model.id,fingerprint:input.galleryFingerprint) }
            for match in input.suggestions { try execute("INSERT INTO people_suggestions VALUES(?,?,?,?)",[.text(match.faceID),.text(match.personID),.real(match.similarity),.real(match.margin)]) }
            try execute("UPDATE people_models SET active=0")
            try execute("UPDATE people_models SET active=1 WHERE id=?",[.text(input.model.id)])
            try execute("UPDATE people_review_batches SET active=0")
            try execute("DELETE FROM people_review_scope_faces")
            let batch = CatalogPeopleReviewBatch(title:"人物整理",selectedImages:processed.count,minFacePixels:1,method:"foundation-v2",detectedFaces:input.faces.count,deferredFaces:input.faces.count-input.reviewFaceIDs.count-input.matches.count,reviewFaces:input.reviewFaceIDs.count)
            try execute("INSERT INTO people_review_batches VALUES(?,?,1) ON CONFLICT(run_id) DO UPDATE SET metadata=excluded.metadata,active=1",[.text(input.runID),.text(try peopleJSON(batch))])
            try execute("DELETE FROM people_review_batch_faces WHERE run_id=?",[.text(input.runID)])
            for face in input.faces { try execute("INSERT INTO people_review_batch_faces VALUES(?,?)",[.text(input.runID),.text(face.id)]) }
            for id in Set(input.reviewFaceIDs + input.matches.map(\.faceID)) { try execute("INSERT INTO people_review_scope_faces VALUES(?)",[.text(id)]) }
        }
    }

    private struct RankedPerson { let personID: String; let score: Double; let margin: Double; let reference: String }
    private func foundationRanking(vector:[Double],refs:[CatalogPeopleFoundationGallery.Reference],vectors:[String:[Double]],rejected:Set<String>,faceID:String) -> [RankedPerson] {
        var best = [String:(Double,String)]()
        for ref in refs where !rejected.contains(faceID+"\u{0}"+ref.personID) {
            guard ref.faceID != faceID,let other = vectors[ref.faceID] else { continue }
            let score = Self.faceCosine(vector,other)
            if score > (best[ref.personID]?.0 ?? -2) { best[ref.personID] = (score,ref.faceID) }
        }
        let sorted = best.sorted { $0.value.0 == $1.value.0 ? $0.key < $1.key : $0.value.0 > $1.value.0 }
        guard let first = sorted.first else { return [] }
        return [.init(personID:first.key,score:first.value.0,margin:min(2,max(0,first.value.0-(sorted.dropFirst().first?.value.0 ?? -1))),reference:first.value.1)]
    }
    private static func faceCosine(_ a:[Double],_ b:[Double]) -> Double {
        guard a.count == b.count else { return -1 }
        var dot=0.0,aa=0.0,bb=0.0
        vDSP_dotprD(a,1,b,1,&dot,vDSP_Length(a.count));vDSP_dotprD(a,1,a,1,&aa,vDSP_Length(a.count));vDSP_dotprD(b,1,b,1,&bb,vDSP_Length(b.count))
        return dot/max(1e-15,sqrt(aa*bb))
    }
    private func foundationVectors(modelID:String) throws -> [String:[Double]] {
        Dictionary(uniqueKeysWithValues:try query("SELECT face_id,vector FROM people_embeddings WHERE model_id=?",[.text(modelID)]) { ($0.string(0),try JSONDecoder().decode([Double].self,from:Data($0.string(1).utf8))) })
    }
    private func saveFoundationMatch(_ match:CatalogPeopleRecognition.Match,runID:String,modelID:String,fingerprint:String) throws {
        try execute("INSERT INTO people_matches VALUES(?,?,?,?,?,?,?) ON CONFLICT(face_id) DO UPDATE SET person_id=excluded.person_id,run_id=excluded.run_id,similarity=excluded.similarity,margin=excluded.margin,gallery_fingerprint=excluded.gallery_fingerprint,method=excluded.method",[.text(match.faceID),.text(match.personID),.text(runID),.real(match.similarity),.real(match.margin),.text(fingerprint),.text("foundation-v2:"+modelID)])
        for id in match.referenceFaceIDs { try execute("INSERT OR IGNORE INTO people_match_references VALUES(?,?)",[.text(match.faceID),.text(id)]) }
    }

    /// Re-identification uses model embeddings already in the local catalog; no NAS/model call.
    func refreshPeopleRecognition() throws {
        try transaction {
            guard let selected = try query("SELECT id,policy FROM people_models WHERE active=1",[],{($0.string(0),$0.string(1))}).first else { return }
            let policy = try JSONDecoder().decode(CatalogPeopleFoundationEnvelope.Policy.self,from:Data(selected.1.utf8))
            let gallery = try peopleFoundationGallery(),vectors = try foundationVectors(modelID:selected.0)
            let refs = gallery.references.filter { vectors[$0.faceID] != nil }
            let rejected = Set(gallery.rejections.map {$0.faceID+"\u{0}"+$0.personID}), excluded = Set(gallery.excludedFaceIDs)
            let referenceIDs = Set(gallery.references.map(\.faceID))
            let eligible = try query("SELECT f.id FROM people_faces f JOIN items i ON i.version_id=f.version_id JOIN sources s ON s.id=i.source_id JOIN people_model_faces mf ON mf.face_id=f.id WHERE f.active=1 AND i.present=1 AND s.enabled=1 AND mf.model_id=? AND mf.recognition_eligible=1",[.text(selected.0)]) { $0.string(0) }
            let runID = "local-identify-"+UUID().uuidString
            try execute("INSERT INTO people_runs VALUES(?,?,?)",[.text(runID),.text(selected.0),.real(Date().timeIntervalSince1970)])
            try execute("INSERT OR IGNORE INTO people_review_scope_faces SELECT face_id FROM people_matches WHERE method LIKE 'foundation-v2:%'")
            try execute("DELETE FROM people_match_references WHERE face_id IN (SELECT face_id FROM people_matches WHERE method LIKE 'foundation-v2:%')")
            try execute("DELETE FROM people_matches WHERE method LIKE 'foundation-v2:%'")
            try execute("DELETE FROM people_suggestions")
            for id in eligible where !referenceIDs.contains(id) && !excluded.contains(id) {
                guard let vector = vectors[id],let best = foundationRanking(vector:vector,refs:refs,vectors:vectors,rejected:rejected,faceID:id).first else { continue }
                if best.score >= policy.acceptSimilarity && best.margin >= policy.minMargin {
                    try saveFoundationMatch(.init(faceID:id,personID:best.personID,similarity:best.score,margin:best.margin,referenceFaceIDs:[best.reference]),runID:runID,modelID:selected.0,fingerprint:gallery.galleryFingerprint)
                } else if best.score >= policy.suggestionSimilarity && !gallery.people.contains(where:{$0.id == best.personID && $0.ignored}) {
                    try execute("INSERT INTO people_suggestions VALUES(?,?,?,?)",[.text(id),.text(best.personID),.real(best.score),.real(best.margin)])
                    try execute("INSERT OR IGNORE INTO people_review_scope_faces VALUES(?)",[.text(id)])
                }
            }
        }
    }

    @discardableResult
    func confirmFaces(_ ids:[String],name:String,personID:String?=nil) throws -> String {
        try storeConfirmedFaces(ids,name:name,personID:personID,refresh:true)
    }

    private func storeConfirmedFaces(_ ids:[String],name:String,personID:String?,refresh:Bool) throws -> String {
        try transaction {
            guard !ids.isEmpty else { throw LibraryDataError(message:"请选择已确认的人脸。") }
            let target: String
            if let personID {
                guard try namedPeople().contains(where:{$0.id == personID}) else { throw LibraryDataError(message:"所选人物不存在。") }
                target=personID
            } else { target = try ensureNamedPerson(name:name).id }
            try reviewEvent("confirm-selected:"+target,faceIDs:ids)
            for id in Set(ids) {
                guard try query("SELECT id FROM people_faces WHERE id=? AND active=1",[.text(id)],{$0.string(0)}).first != nil else { throw LibraryDataError(message:"人脸已过期。") }
                try execute("INSERT INTO people_reviews VALUES(?,?,NULL,?) ON CONFLICT(face_id) DO UPDATE SET person_id=excluded.person_id,override_cluster=NULL,updated_at=excluded.updated_at",[.text(id),.text(target),.real(Date().timeIntervalSince1970)])
                try execute("DELETE FROM people_ignored WHERE face_id=?",[.text(id)])
                try execute("DELETE FROM people_rejections WHERE face_id=? AND person_id=?",[.text(id),.text(target)])
            }
            if refresh { try refreshPeopleRecognition() }
            return target
        }
    }

    func ignorePerson(id:String) throws {
        try transaction {
            guard try query("SELECT id FROM people_entities WHERE id=? AND merged_into IS NULL",[.text(id)],{$0.string(0)}).first != nil else { throw LibraryDataError(message:"人物不存在。") }
            try execute("INSERT OR REPLACE INTO people_identity_ignores VALUES(?,?)",[.text(id),.real(Date().timeIntervalSince1970)])
            try reviewEvent("ignore-person:"+id,faceIDs:[])
            try refreshPeopleRecognition()
        }
    }
    @discardableResult
    func ignoreUnknownFaces(_ ids:[String]) throws -> String {
        try transaction {
            guard !ids.isEmpty else { throw LibraryDataError(message:"请选择要忽略的同一个人的人脸。") }
            let person = UUID().uuidString
            try execute("INSERT INTO people_entities VALUES(?, '已忽略的人物', NULL, ?)",[.text(person),.real(Date().timeIntervalSince1970)])
            _ = try storeConfirmedFaces(ids,name:"",personID:person,refresh:false)
            try ignorePerson(id:person)
            return person
        }
    }
    func ignoredPeople() throws -> [CatalogPerson] {
        try query("SELECT p.id,p.name FROM people_entities p JOIN people_identity_ignores g ON g.person_id=p.id WHERE p.merged_into IS NULL ORDER BY g.updated_at DESC") { CatalogPerson(id:$0.string(0),name:$0.string(1)) }
    }
    func restorePerson(id:String) throws {
        try transaction {
            try execute("DELETE FROM people_identity_ignores WHERE person_id=?",[.text(id)])
            try reviewEvent("restore-person:"+id,faceIDs:[])
            try refreshPeopleRecognition()
        }
    }
    func ignoredPersonFaces(id:String,limit:Int=4) throws -> [CatalogFace] {
        try query("""
            SELECT f.id,i.id,f.version_id,i.filename,f.preview,f.bbox,f.quality,p.id,p.name
            FROM people_faces f JOIN items i ON i.version_id=f.version_id
            LEFT JOIN people_reviews r ON r.face_id=f.id LEFT JOIN people_matches m ON m.face_id=f.id
            JOIN people_entities p ON p.id=coalesce(r.person_id,m.person_id)
            WHERE p.id=? AND f.active=1 ORDER BY f.quality DESC,f.id LIMIT ?
            """,[.text(id),.integer(Int64(max(1,min(120,limit))))]) {
                CatalogFace(id:$0.string(0),assetID:$0.string(1),versionID:$0.string(2),filename:$0.string(3),thumbnailURL:URL(fileURLWithPath:$0.string(4)),bbox:try JSONDecoder().decode([Double].self,from:Data($0.string(5).utf8)),quality:$0.double(6) ?? 0,personID:$0.string(7),personName:$0.string(8),clusterID:nil)
            }
    }
    func setAssetPerson(versionID:String,personID:String,isPresent:Bool) throws {
        try transaction {
            guard try query("SELECT id FROM versions WHERE id=?",[.text(versionID)],{$0.string(0)}).first != nil,
                  try namedPeople().contains(where:{$0.id == personID}) else { throw LibraryDataError(message:"素材或人物不存在。") }
            try execute("INSERT INTO people_asset_reviews VALUES(?,?,?) ON CONFLICT(version_id,person_id) DO UPDATE SET present=excluded.present",[.text(versionID),.text(personID),.integer(isPresent ? 1 : 0)])
            try reviewEvent("asset-person:"+versionID+":"+personID+":"+String(isPresent),faceIDs:[])
        }
    }
}
