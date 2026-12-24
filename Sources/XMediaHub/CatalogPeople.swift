import Foundation
import CryptoKit

struct CatalogPerson: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let name: String
}

struct CatalogFace: Identifiable, Hashable, Sendable {
    let id: String
    let assetID: String
    let versionID: String
    let filename: String
    let thumbnailURL: URL?
    let bbox: [Double]
    let quality: Double
    let personID: String?
    let personName: String?
    let clusterID: String?
    var isAutomatic: Bool = false
    var similarity: Double? = nil
    var suggestedPersonID: String? = nil
    var suggestedPersonName: String? = nil
}

struct CatalogPersonGroup: Identifiable, Hashable, Sendable {
    let id: String
    let isConfirmed: Bool
    let name: String?
    let faceCount: Int
    let photoCount: Int
    let sampleFaces: [CatalogFace]
    var automaticFaceCount: Int = 0
    var suggestedPersonID: String? = nil
    var suggestedPersonName: String? = nil
}

struct CatalogPeopleStats: Sendable {
    let totalImages: Int
    let processedImages: Int
    let detectedFaces: Int
    let pendingGroups: Int
    let confirmedPeople: Int
    let confirmedFaces: Int
    var reviewBatch: CatalogPeopleReviewBatch? = nil
    var pendingMultiGroups: Int = 0
    var pendingSingleFaces: Int = 0
    var automaticFaces: Int = 0
    var ignoredFaces: Int = 0
}

struct CatalogPeopleReviewBatch: Codable, Equatable, Sendable {
    let title: String
    let selectedImages: Int
    let minFacePixels: Int
    let method: String
    var detectedFaces: Int? = nil
    var deferredFaces: Int? = nil
    var reviewFaces: Int? = nil
}

struct CatalogAssetPerson: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let isAutomatic: Bool
}

struct CatalogPeopleRecognition: Codable, Sendable {
    struct Match: Codable, Sendable {
        let faceID: String
        let personID: String
        let similarity: Double
        let margin: Double
        let referenceFaceIDs: [String]
    }
    let galleryFingerprint: String
    let method: String
    let matches: [Match]
}

struct CatalogPeopleGallery: Codable, Sendable {
    struct Exemplar: Codable, Sendable {
        let faceID: String
        let personID: String
        let versionID: String
        let recipe: String
        let embedding: [Double]
        let quality: Double
    }
    struct KnownFace: Codable, Sendable {
        let faceID: String
        let personID: String
        let versionID: String
    }
    let format: String
    let libraryID: String
    let galleryFingerprint: String
    let exemplars: [Exemplar]
    let excludedFaceIDs: [String]
    let visitedVersionIDs: [String]
    let knownFaces: [KnownFace]
}

struct CatalogPeopleEnvelope: Codable, Sendable {
    struct Face: Codable, Sendable {
        let id: String
        let versionID: String
        let bbox: [Double]
        let quality: Double
        let preview: String
        let embedding: [Double]?
        let clusterID: String?
    }
    struct Cluster: Codable, Sendable {
        let id: String
        let minimumSimilarity: Double?
    }
    let format: String
    let libraryID: String
    let runID: String
    let recipe: String
    let previewRoot: String
    let processedVersionIDs: [String]
    let faces: [Face]
    let clusters: [Cluster]
    var reviewBatch: CatalogPeopleReviewBatch? = nil
    var recognition: CatalogPeopleRecognition? = nil
}

extension CatalogDatabase {
    /// Additive component schema: the v2 scanner/importer can keep running while
    /// this independent component evolves. Human reviews never belong to a run.
    func createPeopleTables() throws {
        for sql in [
            "CREATE TABLE IF NOT EXISTS catalog_components(name TEXT PRIMARY KEY,version INTEGER NOT NULL)",
            "CREATE INDEX IF NOT EXISTS current_item_version ON items(version_id,present)",
            "CREATE TABLE IF NOT EXISTS people_runs(id TEXT PRIMARY KEY,recipe TEXT NOT NULL,imported_at REAL NOT NULL)",
            "CREATE TABLE IF NOT EXISTS people_processed(version_id TEXT PRIMARY KEY REFERENCES versions,run_id TEXT NOT NULL REFERENCES people_runs)",
            "CREATE TABLE IF NOT EXISTS people_candidates(id TEXT PRIMARY KEY,run_id TEXT NOT NULL REFERENCES people_runs,minimum_similarity REAL)",
            """
            CREATE TABLE IF NOT EXISTS people_faces(
              id TEXT PRIMARY KEY,version_id TEXT NOT NULL REFERENCES versions,run_id TEXT NOT NULL REFERENCES people_runs,
              cluster_id TEXT REFERENCES people_candidates,bbox TEXT NOT NULL,quality REAL NOT NULL,
              preview TEXT NOT NULL,embedding TEXT,active INTEGER NOT NULL DEFAULT 1)
            """,
            "CREATE INDEX IF NOT EXISTS people_faces_version ON people_faces(version_id,active)",
            "CREATE INDEX IF NOT EXISTS people_faces_cluster ON people_faces(cluster_id,active)",
            "CREATE TABLE IF NOT EXISTS people_entities(id TEXT PRIMARY KEY,name TEXT NOT NULL,merged_into TEXT REFERENCES people_entities,created_at REAL NOT NULL)",
            "CREATE TABLE IF NOT EXISTS people_reviews(face_id TEXT PRIMARY KEY REFERENCES people_faces,person_id TEXT REFERENCES people_entities,override_cluster TEXT,updated_at REAL NOT NULL)",
            "CREATE INDEX IF NOT EXISTS people_reviews_person ON people_reviews(person_id)",
            "CREATE TABLE IF NOT EXISTS people_review_batches(run_id TEXT PRIMARY KEY REFERENCES people_runs,metadata TEXT NOT NULL,active INTEGER NOT NULL DEFAULT 0)",
            "CREATE TABLE IF NOT EXISTS people_review_batch_faces(run_id TEXT NOT NULL REFERENCES people_review_batches,face_id TEXT NOT NULL REFERENCES people_faces,PRIMARY KEY(run_id,face_id))",
            "CREATE INDEX IF NOT EXISTS people_review_batch_face ON people_review_batch_faces(face_id,run_id)",
            "CREATE TABLE IF NOT EXISTS people_review_events(id TEXT PRIMARY KEY,created_at REAL NOT NULL,action TEXT NOT NULL,payload TEXT NOT NULL)",
            "CREATE TABLE IF NOT EXISTS people_ignored(face_id TEXT PRIMARY KEY REFERENCES people_faces,updated_at REAL NOT NULL)",
            "CREATE TABLE IF NOT EXISTS people_matches(face_id TEXT PRIMARY KEY REFERENCES people_faces,person_id TEXT NOT NULL REFERENCES people_entities,run_id TEXT NOT NULL REFERENCES people_runs,similarity REAL NOT NULL,margin REAL NOT NULL,gallery_fingerprint TEXT NOT NULL,method TEXT NOT NULL)",
            "CREATE TABLE IF NOT EXISTS people_match_references(face_id TEXT NOT NULL REFERENCES people_matches,reference_face_id TEXT NOT NULL REFERENCES people_faces,PRIMARY KEY(face_id,reference_face_id))",
            "CREATE TABLE IF NOT EXISTS people_batch_images(run_id TEXT NOT NULL REFERENCES people_runs,version_id TEXT NOT NULL REFERENCES versions,PRIMARY KEY(run_id,version_id))",
            "CREATE TABLE IF NOT EXISTS people_review_scope_faces(face_id TEXT PRIMARY KEY REFERENCES people_faces)",
            "INSERT OR IGNORE INTO people_batch_images SELECT p.run_id,p.version_id FROM people_processed p JOIN people_review_batches b ON b.run_id=p.run_id",
            "INSERT OR IGNORE INTO people_review_scope_faces SELECT bf.face_id FROM people_review_batch_faces bf JOIN people_review_batches b ON b.run_id=bf.run_id WHERE b.active=1",
            """
            CREATE VIEW IF NOT EXISTS people_effective_assignments AS
            SELECT f.id face_id,r.person_id,'human' origin,NULL similarity
            FROM people_faces f JOIN people_reviews r ON r.face_id=f.id
            JOIN people_entities p ON p.id=r.person_id AND p.merged_into IS NULL
            JOIN items i ON i.version_id=f.version_id JOIN sources s ON s.id=i.source_id
            WHERE f.active=1 AND i.present=1 AND s.enabled=1 AND NOT EXISTS(SELECT 1 FROM people_ignored g WHERE g.face_id=f.id)
            UNION ALL
            SELECT f.id,m.person_id,'automatic',m.similarity
            FROM people_faces f JOIN people_matches m ON m.face_id=f.id
            JOIN people_entities p ON p.id=m.person_id AND p.merged_into IS NULL
            JOIN items i ON i.version_id=f.version_id JOIN sources s ON s.id=i.source_id
            WHERE f.active=1 AND i.present=1 AND s.enabled=1
              AND NOT EXISTS(SELECT 1 FROM people_reviews r WHERE r.face_id=f.id)
              AND NOT EXISTS(SELECT 1 FROM people_ignored g WHERE g.face_id=f.id)
              AND EXISTS(SELECT 1 FROM people_match_references x WHERE x.face_id=f.id)
              AND NOT EXISTS(
                SELECT 1 FROM people_match_references x LEFT JOIN people_faces rf ON rf.id=x.reference_face_id
                LEFT JOIN people_reviews rr ON rr.face_id=rf.id
                LEFT JOIN items ri ON ri.version_id=rf.version_id LEFT JOIN sources rs ON rs.id=ri.source_id
                WHERE x.face_id=f.id AND (rr.person_id IS NULL OR rr.person_id<>m.person_id OR rf.active<>1
                  OR coalesce(ri.present,0)<>1 OR coalesce(rs.enabled,0)<>1
                  OR EXISTS(SELECT 1 FROM people_ignored g WHERE g.face_id=rf.id)))
            """,
            "INSERT OR IGNORE INTO catalog_components VALUES('people',1)"
        ] { try execute(sql) }
        guard try query("SELECT version FROM catalog_components WHERE name='people'", [], { $0.integer(0) }).first == 1 else {
            throw LibraryDataError(message: "人物资料需要升级客户端。")
        }
        try createPeopleFoundationTables()
    }

    func ingestPeople(_ envelope: CatalogPeopleEnvelope) throws {
        guard envelope.format == "xmediahub.people.v1", envelope.libraryID == libraryID,
              !envelope.runID.isEmpty, !envelope.recipe.isEmpty, envelope.previewRoot.hasPrefix("/"),
              envelope.previewRoot != "/", envelope.faces.count <= 200_000 else {
            throw LibraryDataError(message: "人物批次不属于当前资料库或格式无效。")
        }
        let processed = Set(envelope.processedVersionIDs)
        let clusters = Set(envelope.clusters.map(\.id))
        if let batch = envelope.reviewBatch {
            guard !batch.title.isEmpty, batch.title.count <= 100,
                  batch.selectedImages == processed.count, batch.selectedImages >= 0,
                  (1...100_000).contains(batch.minFacePixels),
                  !batch.method.isEmpty, batch.method.count <= 200 else {
                throw LibraryDataError(message: "人物标注批次的范围无效。")
            }
        }
        guard processed.count == envelope.processedVersionIDs.count,
              clusters.count == envelope.clusters.count,
              Set(envelope.faces.map(\.id)).count == envelope.faces.count else {
            throw LibraryDataError(message: "人物批次包含重复记录。")
        }
        let root = URL(fileURLWithPath: envelope.previewRoot,isDirectory:true).standardizedFileURL
        var groupVersions = Set<String>()
        for cluster in envelope.clusters {
            guard !cluster.id.isEmpty, cluster.id.count <= 240,
                  cluster.minimumSimilarity.map({ $0.isFinite && (-1...1).contains($0) }) ?? true else {
                throw LibraryDataError(message: "人物分组参数无效。")
            }
        }
        for face in envelope.faces {
            guard !face.id.isEmpty, face.id.count <= 240, processed.contains(face.versionID),
                  face.bbox.count == 4, face.bbox.allSatisfy({ $0.isFinite && (0...1).contains($0) }),
                  face.bbox[2] > 0, face.bbox[3] > 0,
                  face.bbox[0] + face.bbox[2] <= 1.00001, face.bbox[1] + face.bbox[3] <= 1.00001,
                  face.quality.isFinite, (0...1).contains(face.quality),
                  !face.preview.isEmpty, !face.preview.hasPrefix("/"),
                  face.preview.split(separator:"/",omittingEmptySubsequences:false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  !face.preview.contains("\\"),!face.preview.contains("\0") else {
                throw LibraryDataError(message: "人脸定位或预览引用无效。")
            }
            if let embedding = face.embedding {
                let norm = embedding.reduce(0) { $0 + $1 * $1 }
                guard embedding.count == 128, embedding.allSatisfy(\.isFinite), (0.95...1.05).contains(norm) else {
                    throw LibraryDataError(message: "人脸特征向量无效。")
                }
            }
            if let cluster = face.clusterID {
                guard clusters.contains(cluster), groupVersions.insert(cluster + "\u{0}" + face.versionID).inserted else {
                    throw LibraryDataError(message: "同一照片的多个人脸不能自动归入同一人物候选组。")
                }
            }
        }
        try transaction {
            let gallery = envelope.recognition != nil ? try makePeopleGallery() : nil
            if let recognition = envelope.recognition, let gallery {
                try validateRecognition(recognition, envelope:envelope, gallery:gallery)
            }
            if let oldRecipe = try query("SELECT recipe FROM people_runs WHERE id=?",[.text(envelope.runID)],{$0.string(0)}).first,
               oldRecipe != envelope.recipe { throw LibraryDataError(message:"人物批次 ID 已绑定其他配方。") }
            for version in processed {
                guard try query("""
                    SELECT i.id FROM items i JOIN sources s ON s.id=i.source_id
                    WHERE i.version_id=? AND i.present=1 AND s.enabled=1 AND i.kind='image'
                    """, [.text(version)], { $0.string(0) }).first != nil else {
                    throw LibraryDataError(message: "人物批次包含过期或未登记的图片版本。")
                }
            }
            try execute("INSERT INTO people_runs VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET imported_at=excluded.imported_at",
                        [.text(envelope.runID),.text(envelope.recipe),.real(Date().timeIntervalSince1970)])
            for cluster in envelope.clusters {
                try execute("INSERT INTO people_candidates VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET run_id=excluded.run_id,minimum_similarity=excluded.minimum_similarity",
                            [.text(cluster.id),.text(envelope.runID),cluster.minimumSimilarity.map(CatalogValue.real) ?? .null])
            }
            for version in processed {
                // A focused review only selects existing observations. Small faces
                // and human-confirmed faces outside its scope remain searchable.
                if envelope.reviewBatch == nil {
                    try execute("UPDATE people_faces SET active=0 WHERE version_id=?", [.text(version)])
                }
                try execute("INSERT INTO people_processed VALUES(?,?) ON CONFLICT(version_id) DO UPDATE SET run_id=excluded.run_id",
                            [.text(version),.text(envelope.runID)])
            }
            for face in envelope.faces {
                // A stable face ID cannot silently change its input identity.
                if let old = try query("SELECT f.version_id,f.bbox,r.recipe FROM people_faces f JOIN people_runs r ON r.id=f.run_id WHERE f.id=?", [.text(face.id)], { ($0.string(0),$0.string(1),$0.string(2)) }).first {
                    let oldBox = (try? JSONDecoder().decode([Double].self,from:Data(old.1.utf8))) ?? []
                    guard old.0 == face.versionID,old.2 == envelope.recipe,oldBox.count == 4,
                          zip(oldBox,face.bbox).allSatisfy({abs($0.0 - $0.1) < 0.00001}) else {
                        throw LibraryDataError(message:"人脸 ID 与原素材版本、配方或定位冲突。")
                    }
                }
                let box = String(decoding: try JSONEncoder().encode(face.bbox), as: UTF8.self)
                let embedding = try face.embedding.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
                try execute("""
                    INSERT INTO people_faces(id,version_id,run_id,cluster_id,bbox,quality,preview,embedding,active) VALUES(?,?,?,?,?,?,?,?,1)
                    ON CONFLICT(id) DO UPDATE SET run_id=excluded.run_id,cluster_id=excluded.cluster_id,
                    bbox=excluded.bbox,quality=excluded.quality,preview=excluded.preview,embedding=excluded.embedding,active=1
                    """, [.text(face.id),.text(face.versionID),.text(envelope.runID),face.clusterID.map(CatalogValue.text) ?? .null,
                          .text(box),.real(face.quality),.text(root.path + "/" + face.preview),embedding.map(CatalogValue.text) ?? .null])
            }
            if let recognition = envelope.recognition {
                for face in envelope.faces {
                    try execute("DELETE FROM people_match_references WHERE face_id=?",[.text(face.id)])
                    try execute("DELETE FROM people_matches WHERE face_id=?",[.text(face.id)])
                }
                for match in recognition.matches {
                    try execute("INSERT INTO people_matches VALUES(?,?,?,?,?,?,?)",[.text(match.faceID),.text(match.personID),.text(envelope.runID),.real(match.similarity),.real(match.margin),.text(recognition.galleryFingerprint),.text(recognition.method)])
                    for reference in match.referenceFaceIDs {
                        try execute("INSERT INTO people_match_references VALUES(?,?)",[.text(match.faceID),.text(reference)])
                    }
                }
            }
            if let batch = envelope.reviewBatch {
                for version in processed { try execute("INSERT OR IGNORE INTO people_batch_images VALUES(?,?)",[.text(envelope.runID),.text(version)]) }
                if envelope.recognition == nil { try execute("DELETE FROM people_review_scope_faces") }
                for face in envelope.faces { try execute("INSERT OR IGNORE INTO people_review_scope_faces VALUES(?)",[.text(face.id)]) }
                let metadata = String(decoding: try JSONEncoder().encode(batch), as: UTF8.self)
                try execute("UPDATE people_review_batches SET active=0")
                try execute("INSERT INTO people_review_batches VALUES(?,?,1) ON CONFLICT(run_id) DO UPDATE SET metadata=excluded.metadata,active=1",
                            [.text(envelope.runID),.text(metadata)])
                try execute("DELETE FROM people_review_batch_faces WHERE run_id=?", [.text(envelope.runID)])
                for face in envelope.faces {
                    try execute("INSERT INTO people_review_batch_faces VALUES(?,?)", [.text(envelope.runID),.text(face.id)])
                }
            } else {
                // A later full extraction returns review to its full scope;
                // obsolete sampled face IDs must not hide new observations.
                try execute("UPDATE people_review_batches SET active=0")
                try execute("DELETE FROM people_review_scope_faces")
            }
        }
    }

    private var peopleActiveBatchScope: String { """
        (NOT EXISTS(SELECT 1 FROM people_review_batches WHERE active=1) OR id IN (
          SELECT bf.face_id FROM people_review_batch_faces bf JOIN people_review_batches b ON b.run_id=bf.run_id WHERE b.active=1))
        """ }

    func assetPeople(versionID: String) throws -> [CatalogAssetPerson] {
        try query("""
            SELECT a.person_id,p.name,a.is_automatic FROM people_asset_assignments a
            JOIN people_entities p ON p.id=a.person_id WHERE a.version_id=? ORDER BY p.name
            """,[.text(versionID)]) { CatalogAssetPerson(id:$0.string(0),name:$0.string(1),isAutomatic:$0.integer(2) != 0) }
    }

    func peopleGallery() throws -> CatalogPeopleGallery {
        try transaction(readOnly:true) { try makePeopleGallery() }
    }

    private func makePeopleGallery() throws -> CatalogPeopleGallery {
        let records = try query("""
            SELECT f.id,r.person_id,f.version_id,pr.recipe,f.embedding,f.quality FROM people_faces f
            JOIN people_reviews r ON r.face_id=f.id JOIN people_entities p ON p.id=r.person_id AND p.merged_into IS NULL
            JOIN people_runs pr ON pr.id=f.run_id JOIN items i ON i.version_id=f.version_id JOIN sources s ON s.id=i.source_id
            WHERE f.active=1 AND i.present=1 AND s.enabled=1
              AND NOT EXISTS(SELECT 1 FROM people_ignored g WHERE g.face_id=f.id) ORDER BY f.id
            """) { ($0.string(0),$0.string(1),$0.string(2),$0.string(3),$0.optionalString(4),$0.double(5) ?? 0) }
        let known = records.map { CatalogPeopleGallery.KnownFace(faceID:$0.0,personID:$0.1,versionID:$0.2) }
        let exemplars: [CatalogPeopleGallery.Exemplar] = records.compactMap { row in
            guard let text = row.4, let vector = try? JSONDecoder().decode([Double].self,from:Data(text.utf8)),
                  vector.count == 128,vector.allSatisfy(\.isFinite),
                  (0.95...1.05).contains(vector.reduce(0){$0+$1*$1}) else { return nil }
            return .init(faceID:row.0,personID:row.1,versionID:row.2,recipe:row.3,embedding:vector,quality:row.5)
        }
        let excluded = try query("SELECT face_id FROM people_reviews UNION SELECT face_id FROM people_ignored ORDER BY 1") { $0.string(0) }
        let visited = try query("""
            SELECT version_id FROM people_batch_images UNION
            SELECT f.version_id FROM people_faces f JOIN people_reviews r ON r.face_id=f.id UNION
            SELECT f.version_id FROM people_faces f JOIN people_ignored g ON g.face_id=f.id ORDER BY 1
            """) { $0.string(0) }
        // Identity decisions, not machine results or batch progress, invalidate a
        // gallery snapshot. Deterministic JSON also binds exact reference vectors.
        let reviews = try query("SELECT face_id,coalesce(person_id,''),coalesce(override_cluster,''),printf('%.17g',updated_at) FROM people_reviews ORDER BY face_id") {
            [$0.string(0),$0.string(1),$0.string(2),$0.string(3)] }
        let ignored = try query("SELECT face_id,printf('%.17g',updated_at) FROM people_ignored ORDER BY face_id") { [$0.string(0),$0.string(1)] }
        let entities = try query("SELECT id,name,coalesce(merged_into,'') FROM people_entities ORDER BY id") { [$0.string(0),$0.string(1),$0.string(2)] }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var bytes = try encoder.encode(exemplars)
        bytes.append(try encoder.encode(known)); bytes.append(try encoder.encode(reviews))
        bytes.append(try encoder.encode(ignored)); bytes.append(try encoder.encode(entities))
        let fingerprint = SHA256.hash(data:bytes).map { String(format:"%02x",$0) }.joined()
        return .init(format:"xmediahub.people-gallery.v1",libraryID:libraryID,galleryFingerprint:fingerprint,
                     exemplars:exemplars,excludedFaceIDs:excluded,visitedVersionIDs:visited,knownFaces:known)
    }

    private func validateRecognition(_ recognition: CatalogPeopleRecognition, envelope: CatalogPeopleEnvelope, gallery: CatalogPeopleGallery) throws {
        guard envelope.reviewBatch != nil,!recognition.method.isEmpty,recognition.method.count <= 200,
              recognition.galleryFingerprint == gallery.galleryFingerprint else {
            throw LibraryDataError(message:"人物标注已更新，请用最新参考库重新匹配后导入。")
        }
        let faces = Dictionary(uniqueKeysWithValues:envelope.faces.map { ($0.id,$0) })
        let references = Dictionary(uniqueKeysWithValues:gallery.exemplars.map { ($0.faceID,$0) })
        let excluded = Set(gallery.excludedFaceIDs)
        var seen = Set<String>(), occupied = Set<String>()
        for known in gallery.knownFaces { occupied.insert(known.versionID + "\u{0}" + known.personID) }
        for match in recognition.matches {
            guard let face = faces[match.faceID],let vector = face.embedding,
                  !excluded.contains(face.id),seen.insert(face.id).inserted,
                  match.similarity.isFinite,(0.70...1.000001).contains(match.similarity),
                  match.margin.isFinite,(0.08...2.000001).contains(match.margin),
                  !match.referenceFaceIDs.isEmpty,Set(match.referenceFaceIDs).count == match.referenceFaceIDs.count,
                  occupied.insert(face.versionID + "\u{0}" + match.personID).inserted else {
                throw LibraryDataError(message:"自动人物关联存在无效、已处理或同图冲突记录。")
            }
            func cosine(_ other: [Double]) -> Double {
                let norm = sqrt(vector.reduce(0){$0+$1*$1} * other.reduce(0){$0+$1*$1})
                return zip(vector,other).reduce(0){$0+$1.0*$1.1}/norm
            }
            var supportVersions = Set<String>()
            for id in match.referenceFaceIDs {
                guard let ref = references[id],ref.personID == match.personID,ref.recipe == envelope.recipe,
                      ref.versionID != face.versionID,cosine(ref.embedding) >= 0.65-0.000001 else {
                    throw LibraryDataError(message:"自动关联引用了无效或非人工确认的人脸样本。")
                }
                supportVersions.insert(ref.versionID)
            }
            var scores = [String:Double]()
            for reference in gallery.exemplars where reference.recipe == envelope.recipe && reference.versionID != face.versionID {
                scores[reference.personID] = max(scores[reference.personID] ?? -1,cosine(reference.embedding))
            }
            let referenceCount = Set(gallery.exemplars.filter { $0.personID == match.personID && $0.recipe == envelope.recipe && $0.versionID != face.versionID }.map(\.versionID)).count
            let requiredScore = referenceCount >= 2 ? 0.70 : 0.80
            let gap = (scores[match.personID] ?? -1) - (scores.filter{$0.key != match.personID}.map(\.value).max() ?? -1)
            guard let score = scores[match.personID],score >= requiredScore-0.000001,
                  supportVersions.count >= min(2,referenceCount),
                  abs(match.similarity - score) <= 0.00001,
                  match.margin <= gap + 0.00001, gap >= 0.08-0.000001 else {
                throw LibraryDataError(message:"自动关联的相似度或候选差距不足，需继续人工确认。")
            }
        }
    }

    private var ignoredCurrent: String { """
        SELECT f.id,i.id asset_id,f.version_id,i.filename,f.preview,f.bbox,f.quality,
               r.person_id,p.name,coalesce(r.override_cluster,f.cluster_id,'single-'||f.id) candidate_id
        FROM people_ignored g JOIN people_faces f ON f.id=g.face_id
        JOIN items i ON i.version_id=f.version_id JOIN sources s ON s.id=i.source_id
        LEFT JOIN people_reviews r ON r.face_id=f.id LEFT JOIN people_entities p ON p.id=r.person_id
        WHERE f.active=1 AND i.present=1 AND s.enabled=1
        """ }

    private func ignoredFaceCount() throws -> Int {
        try query("SELECT count(*) FROM (" + ignoredCurrent + ")") { Int($0.integer(0)) }.first ?? 0
    }

    func ignoredPeopleFaces(limit: Int = 120, offset: Int = 0) throws -> [CatalogFace] {
        try query(ignoredCurrent + " ORDER BY g.updated_at DESC,f.id LIMIT ? OFFSET ?",
                  [.integer(Int64(min(500,max(1,limit)))),.integer(Int64(max(0,offset)))]) { row in
            CatalogFace(id:row.string(0),assetID:row.string(1),versionID:row.string(2),filename:row.string(3),
                        thumbnailURL:URL(fileURLWithPath:row.string(4),isDirectory:false),
                        bbox:(try? JSONDecoder().decode([Double].self,from:Data(row.string(5).utf8))) ?? [],quality:row.double(6) ?? 0,
                        personID:row.optionalString(7),personName:row.optionalString(8),clusterID:row.optionalString(9))
        }
    }

    func ignorePeopleGroup(groupID: String, isConfirmed: Bool) throws {
        try transaction {
            let predicate = isConfirmed ? "person_id=?" : "person_id IS NULL AND candidate_id=? AND \(peopleReviewScope)"
            let ids = try query(peopleCurrent + "SELECT id FROM current_faces WHERE " + predicate,[.text(groupID)]) { $0.string(0) }
            try setIgnored(ids)
        }
    }

    func ignoreFaces(_ ids: [String]) throws {
        try transaction { try setIgnored(ids) }
    }

    private func setIgnored(_ ids: [String]) throws {
        for id in Set(ids) {
            guard try query("SELECT id FROM people_faces WHERE id=? AND active=1",[.text(id)],{$0.string(0)}).first != nil else {
                throw LibraryDataError(message:"待忽略的人脸已经过期。")
            }
        }
        try reviewEvent("ignore",faceIDs:Array(Set(ids)))
        for id in Set(ids) { try execute("INSERT INTO people_ignored VALUES(?,?) ON CONFLICT(face_id) DO UPDATE SET updated_at=excluded.updated_at",[.text(id),.real(Date().timeIntervalSince1970)]) }
    }

    func restoreIgnoredFaces(_ ids: [String]) throws {
        try transaction {
            try reviewEvent("restore-ignore",faceIDs:Array(Set(ids)))
            for id in Set(ids) { try execute("DELETE FROM people_ignored WHERE face_id=?",[.text(id)]) }
        }
    }

    func confirmAutomaticFaces(_ ids: [String]) throws {
        try transaction {
            var accepted = [(String,String)]()
            for id in Set(ids) {
                guard let person = try query("SELECT person_id FROM people_effective_assignments WHERE face_id=? AND origin='automatic'",[.text(id)],{$0.string(0)}).first else {
                    throw LibraryDataError(message:"请只选择当前仍有效的自动关联人脸。")
                }
                accepted.append((id,person))
            }
            try reviewEvent("confirm-automatic",faceIDs:accepted.map(\.0))
            for (id,person) in accepted { try execute("INSERT INTO people_reviews VALUES(?,?,NULL,?)",[.text(id),.text(person),.real(Date().timeIntervalSince1970)]) }
        }
    }

    private var peopleCurrent: String { """
        WITH current_faces AS (
          SELECT f.*,i.id asset_id,i.filename,a.person_id,p.name person_name,a.origin,a.similarity,
                 coalesce(r.override_cluster,f.cluster_id,'single-'||f.id) candidate_id,sp.id suggested_person_id,sp.name suggested_person_name
          FROM people_faces f JOIN items i ON i.version_id=f.version_id
          JOIN sources s ON s.id=i.source_id LEFT JOIN people_reviews r ON r.face_id=f.id
          LEFT JOIN people_effective_assignments a ON a.face_id=f.id
          LEFT JOIN people_entities p ON p.id=a.person_id
          LEFT JOIN people_suggestions sg ON sg.face_id=f.id
          LEFT JOIN people_entities sp ON sp.id=sg.person_id AND sp.merged_into IS NULL
            AND NOT EXISTS(SELECT 1 FROM people_identity_ignores ig WHERE ig.person_id=sp.id)
          WHERE f.active=1 AND i.present=1 AND s.enabled=1 AND NOT EXISTS(SELECT 1 FROM people_ignored g WHERE g.face_id=f.id)
            AND NOT EXISTS(SELECT 1 FROM people_identity_ignores ig WHERE ig.person_id=r.person_id)
            AND NOT EXISTS(SELECT 1 FROM people_matches im JOIN people_identity_ignores ig ON ig.person_id=im.person_id WHERE im.face_id=f.id AND r.person_id IS NULL))
        """ }

    /// Applies only to pending review, never to confirmed identities or search.
    private var peopleReviewScope: String { """
        (NOT EXISTS(SELECT 1 FROM people_review_batches WHERE active=1) OR id IN (
          SELECT face_id FROM people_review_scope_faces))
        """ }

    func peopleReviewBatch() throws -> CatalogPeopleReviewBatch? {
        try query("SELECT metadata FROM people_review_batches WHERE active=1 LIMIT 1") {
            try JSONDecoder().decode(CatalogPeopleReviewBatch.self, from: Data($0.string(0).utf8))
        }.first
    }

    func namedPeople() throws -> [CatalogPerson] {
        try query("SELECT id,name FROM people_entities WHERE merged_into IS NULL AND NOT EXISTS(SELECT 1 FROM people_identity_ignores g WHERE g.person_id=people_entities.id) ORDER BY name,id") {
            CatalogPerson(id: $0.string(0), name: $0.string(1))
        }
    }

    /// A voice can establish a named person without inventing a face observation.
    /// Existing names resolve to the same entity used by the photo review flow.
    func ensureNamedPerson(name: String) throws -> CatalogPerson {
        let label = try checkedPersonName(name)
        return try transaction {
            if let person = try namedPeople().first(where: { $0.name == label }) { return person }
            let person = CatalogPerson(id: UUID().uuidString, name: label)
            try execute("INSERT INTO people_entities VALUES(?,?,NULL,?)", [
                .text(person.id), .text(person.name), .real(Date().timeIntervalSince1970)
            ])
            try reviewEvent("create-person-from-voice:" + person.id, faceIDs: [])
            return person
        }
    }

    /// Follow identity merges without rewriting observations or voice reviews.
    func canonicalPerson(id: String) throws -> CatalogPerson? {
        try transaction(readOnly: true) {
            var current = id
            var visited = Set<String>()
            while visited.insert(current).inserted {
                guard let row = try query("SELECT id,name,merged_into FROM people_entities WHERE id=?", [.text(current)], {
                    (CatalogPerson(id: $0.string(0), name: $0.string(1)), $0.optionalString(2))
                }).first else { return nil }
                guard let next = row.1 else { return row.0 }
                current = next
            }
            throw LibraryDataError(message: "人物合并记录存在循环，请检查资料库。")
        }
    }

    func peopleStats() throws -> CatalogPeopleStats {
        let totals = try counts()
        let processed = try query("""
            SELECT count(*) FROM people_processed p JOIN people_runs run ON run.id=p.run_id
            JOIN items i ON i.version_id=p.version_id JOIN sources s ON s.id=i.source_id
            WHERE i.present=1 AND s.enabled=1 AND i.kind='image'
              AND (NOT EXISTS(SELECT 1 FROM people_models WHERE active=1) OR run.recipe IN (SELECT id FROM people_models WHERE active=1))
            """) { Int($0.integer(0)) }.first ?? 0
        let values = try query(peopleCurrent + """
            SELECT coalesce(sum(\(peopleActiveBatchScope)),0),count(DISTINCT CASE WHEN person_id IS NULL AND \(peopleReviewScope) THEN candidate_id END),
                   count(DISTINCT person_id),coalesce(sum(origin='human'),0),coalesce(sum(origin='automatic' AND \(peopleActiveBatchScope)),0) FROM current_faces
            """) { (Int($0.integer(0)),Int($0.integer(1)),Int($0.integer(2)),Int($0.integer(3)),Int($0.integer(4))) }.first ?? (0,0,0,0,0)
        let pendingSizes = try query(peopleCurrent + """
            SELECT coalesce(sum(face_count>1 OR suggested=1),0),coalesce(sum(face_count=1 AND suggested=0),0) FROM (
              SELECT count(*) face_count,max(suggested_person_id IS NOT NULL) suggested FROM current_faces
              WHERE person_id IS NULL AND \(peopleReviewScope) GROUP BY candidate_id)
            """) { (Int($0.integer(0)),Int($0.integer(1))) }.first ?? (0,0)
        return CatalogPeopleStats(totalImages:totals.images,processedImages:processed,detectedFaces:values.0,
                                  pendingGroups:values.1,confirmedPeople:try namedPeople().count,confirmedFaces:values.3,
                                  reviewBatch:try peopleReviewBatch(),pendingMultiGroups:pendingSizes.0,pendingSingleFaces:pendingSizes.1,automaticFaces:values.4,ignoredFaces:try ignoredFaceCount())
    }

    /// The same effective tags used by asset details and card counts, including
    /// manual tags without a detected face. Never turn these into face references.
    func assetsForPerson(_ personID: String, after cursor: CatalogAsset? = nil, limit: Int = 60) throws -> [CatalogAsset] {
        var sql = Self.selectItems + """
             JOIN people_asset_assignments a ON a.version_id=v.id
             WHERE a.person_id=? AND i.present=1 AND s.enabled=1
            """
        var args = [CatalogValue.text(personID)]
        if let cursor {
            sql += " AND (coalesce(v.capture_day,''), i.id) < (?,?)"
            args += [.text(cursor.captureDay ?? ""), .text(cursor.id)]
        }
        sql += " ORDER BY coalesce(v.capture_day,'') DESC, i.id DESC LIMIT ?"
        args.append(.integer(Int64(min(max(1, limit), 500))))
        return try query(sql, args, decode)
    }

    func peopleGroups(isConfirmed: Bool? = nil, includeSinglePending: Bool = true, limit: Int = 200, offset: Int = 0) throws -> [CatalogPersonGroup] {
        if isConfirmed == true {
            let people = try namedPeople().dropFirst(max(0,offset)).prefix(min(500,max(1,limit)))
            return try people.map { person in
                let counts = try query(peopleCurrent + "SELECT count(*),coalesce(sum(origin='automatic'),0) FROM current_faces WHERE person_id=?",[.text(person.id)],{(Int($0.integer(0)),Int($0.integer(1)))}).first ?? (0,0)
                let photos = try query("SELECT count(DISTINCT a.version_id) FROM people_asset_assignments a JOIN items i ON i.version_id=a.version_id JOIN sources s ON s.id=i.source_id WHERE a.person_id=? AND i.present=1 AND s.enabled=1",[.text(person.id)],{Int($0.integer(0))}).first ?? 0
                return CatalogPersonGroup(id:person.id,isConfirmed:true,name:person.name,faceCount:counts.0,photoCount:photos,sampleFaces:try peopleFaces(groupID:person.id,isConfirmed:true,limit:4),automaticFaceCount:counts.1)
            }
        }
        let filter = isConfirmed.map { $0 ? "WHERE person_id IS NOT NULL" : "WHERE person_id IS NULL AND \(peopleReviewScope)" }
            ?? "WHERE person_id IS NOT NULL OR \(peopleReviewScope)"
        let groupFilter = includeSinglePending ? "" : "HAVING person_id IS NOT NULL OR count(*) > 1 OR max(suggested_person_id IS NOT NULL)=1"
        let records = try query(peopleCurrent + """
            SELECT coalesce(person_id,candidate_id) group_id,person_id IS NOT NULL,person_name,count(*),count(DISTINCT asset_id),sum(origin='automatic')
            FROM current_faces \(filter) GROUP BY group_id,person_id IS NOT NULL \(groupFilter)
            ORDER BY person_id IS NOT NULL, count(DISTINCT asset_id) DESC,max(quality) DESC,group_id LIMIT ? OFFSET ?
            """, [.integer(Int64(min(500,max(1,limit)))),.integer(Int64(max(0,offset)))]) {
                ($0.string(0),$0.integer(1) != 0,$0.optionalString(2),Int($0.integer(3)),Int($0.integer(4)),Int($0.integer(5)))
            }
        return try records.map { row in
            CatalogPersonGroup(id:row.0,isConfirmed:row.1,name:row.2,faceCount:row.3,photoCount:row.4,
                               sampleFaces:try peopleFaces(groupID:row.0,isConfirmed:row.1,limit:4),automaticFaceCount:row.5,
                               suggestedPersonID:try peopleFaces(groupID:row.0,isConfirmed:row.1,limit:1).first?.suggestedPersonID,
                               suggestedPersonName:try peopleFaces(groupID:row.0,isConfirmed:row.1,limit:1).first?.suggestedPersonName)
        }
    }

    func peopleFaces(groupID: String, isConfirmed: Bool, limit: Int = 120, offset: Int = 0) throws -> [CatalogFace] {
        let predicate = isConfirmed ? "person_id=?" : "person_id IS NULL AND candidate_id=? AND \(peopleReviewScope)"
        return try query(peopleCurrent + """
            SELECT id,asset_id,version_id,filename,preview,bbox,quality,person_id,person_name,candidate_id,origin,similarity,suggested_person_id,suggested_person_name
            FROM current_faces WHERE \(predicate) ORDER BY quality DESC,id LIMIT ? OFFSET ?
            """, [.text(groupID),.integer(Int64(min(500,max(1,limit)))),.integer(Int64(max(0,offset)))]) { row in
                CatalogFace(id:row.string(0),assetID:row.string(1),versionID:row.string(2),filename:row.string(3),
                            thumbnailURL:row.optionalString(4).map { URL(fileURLWithPath:$0,isDirectory:false) },
                            bbox:(try? JSONDecoder().decode([Double].self,from:Data(row.string(5).utf8))) ?? [],
                            quality:row.double(6) ?? 0,personID:row.optionalString(7),personName:row.optionalString(8),clusterID:row.optionalString(9),isAutomatic:row.optionalString(10) == "automatic",similarity:row.double(11),suggestedPersonID:row.optionalString(12),suggestedPersonName:row.optionalString(13))
            }
    }

    private func checkedPersonName(_ name: String) throws -> String {
        let value = name.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.isEmpty,value.count <= 100,!value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw LibraryDataError(message:"请输入 1–100 个字的姓名或称呼。")
        }
        return value
    }

    func reviewEvent(_ action: String, faceIDs: [String]) throws {
        var before = [[String:String]]()
        for id in faceIDs {
            let row = try query("SELECT person_id,override_cluster FROM people_reviews WHERE face_id=?",[.text(id)]) {
                ["faceID":id,"personID":$0.optionalString(0) ?? "","groupID":$0.optionalString(1) ?? ""]
            }.first ?? ["faceID":id,"personID":"","groupID":""]
            before.append(row)
        }
        let payload = String(decoding:try JSONEncoder().encode(before),as:UTF8.self)
        try execute("INSERT INTO people_review_events VALUES(?,?,?,?)",[.text(UUID().uuidString),.real(Date().timeIntervalSince1970),.text(action),.text(payload)])
    }

    @discardableResult
    func confirmPeopleGroup(groupID: String, name: String, personID: String? = nil, excludingFaceIDs: Set<String> = []) throws -> String {
        try transaction {
            let faces = try query(peopleCurrent + "SELECT id FROM current_faces WHERE person_id IS NULL AND candidate_id=? AND \(peopleReviewScope)",[.text(groupID)]) { $0.string(0) }
            let accepted = faces.filter { !excludingFaceIDs.contains($0) }
            guard !accepted.isEmpty else { throw LibraryDataError(message:"请先选择待确认的人脸。") }
            let target: String
            if let personID {
                guard try namedPeople().contains(where:{$0.id == personID}) else { throw LibraryDataError(message:"所选人物已合并或不存在。") }
                target = personID
            } else {
                let label = try checkedPersonName(name)
                guard try !namedPeople().contains(where:{$0.name == label}) else { throw LibraryDataError(message:"已有同名人物，请选择关联已有姓名。") }
                target = UUID().uuidString
                try execute("INSERT INTO people_entities VALUES(?,?,NULL,?)",[.text(target),.text(label),.real(Date().timeIntervalSince1970)])
            }
            try reviewEvent("confirm:" + target,faceIDs:accepted)
            for id in accepted {
                try execute("""
                    INSERT INTO people_reviews VALUES(?,?,NULL,?) ON CONFLICT(face_id) DO UPDATE SET person_id=excluded.person_id,updated_at=excluded.updated_at
                    """,[.text(id),.text(target),.real(Date().timeIntervalSince1970)])
            }
            return target
        }
    }

    func renamePerson(id: String, name: String) throws {
        let label = try checkedPersonName(name)
        try transaction {
            let people = try namedPeople()
            guard let original = people.first(where:{$0.id == id}) else { throw LibraryDataError(message:"此人物已不存在。") }
            guard !people.contains(where:{$0.id != id && $0.name == label}) else { throw LibraryDataError(message:"已有同名人物，可使用合并人物。") }
            try reviewEvent("rename:" + id + ":" + original.name,faceIDs:[])
            try execute("UPDATE people_entities SET name=? WHERE id=?",[.text(label),.text(id)])
        }
    }

    @discardableResult
    func splitFaces(_ ids: [String]) throws -> String {
        let group = "manual-" + UUID().uuidString
        try moveFaces(ids,group:group)
        return group
    }

    func excludeFaces(_ ids: [String]) throws { try moveFaces(ids,group:nil) }
    func unassignFaces(_ ids: [String]) throws {
        if try query("SELECT id FROM people_models WHERE active=1",[],{$0.string(0)}).first == nil { _ = try splitFaces(ids);return }
        try transaction {
            for id in ids {
                let person = try query("SELECT person_id FROM people_effective_assignments WHERE face_id=?",[.text(id)],{$0.string(0)}).first
                if let person { try execute("INSERT OR IGNORE INTO people_rejections VALUES(?,?)",[.text(id),.text(person)]) }
            }
            _ = try splitFaces(ids)
            for id in ids { try execute("INSERT OR IGNORE INTO people_review_scope_faces VALUES(?)",[.text(id)]) }
            try refreshPeopleRecognition()
        }
    }

    private func moveFaces(_ ids: [String], group: String?) throws {
        guard !ids.isEmpty else { return }
        try transaction {
            for id in Set(ids) {
                guard try query(peopleCurrent + "SELECT id FROM current_faces WHERE id=?",[.text(id)],{$0.string(0)}).first != nil else {
                    throw LibraryDataError(message:"所选人脸已不在当前资料库。")
                }
            }
            try reviewEvent(group == nil ? "exclude" : "split",faceIDs:Array(Set(ids)))
            for id in Set(ids) {
                try execute("""
                    INSERT INTO people_reviews VALUES(?,NULL,?,?) ON CONFLICT(face_id) DO UPDATE SET person_id=NULL,override_cluster=excluded.override_cluster,updated_at=excluded.updated_at
                    """,[.text(id),.text(group ?? "manual-single-" + id),.real(Date().timeIntervalSince1970)])
            }
        }
    }

    func mergePeople(sourceID: String, into targetID: String) throws {
        guard sourceID != targetID else { throw LibraryDataError(message:"请选择另一个人物。") }
        try transaction {
            let ids = Set(try namedPeople().map(\.id))
            guard ids.contains(sourceID),ids.contains(targetID) else { throw LibraryDataError(message:"所选人物已合并或不存在。") }
            let faces = try query("SELECT face_id FROM people_reviews WHERE person_id=?",[.text(sourceID)]) { $0.string(0) }
            try reviewEvent("merge:" + sourceID + ":" + targetID,faceIDs:faces)
            try execute("UPDATE people_reviews SET person_id=?,updated_at=? WHERE person_id=?",[.text(targetID),.real(Date().timeIntervalSince1970),.text(sourceID)])
            try execute("UPDATE people_matches SET person_id=? WHERE person_id=?",[.text(targetID),.text(sourceID)])
            // Preserve per-asset human choices; the destination's explicit
            // choice wins if both identities were edited on the same asset.
            try execute("INSERT OR IGNORE INTO people_asset_reviews SELECT version_id,?,present FROM people_asset_reviews WHERE person_id=?",[.text(targetID),.text(sourceID)])
            try execute("DELETE FROM people_asset_reviews WHERE person_id=?",[.text(sourceID)])
            // A rejected identity remains rejected after its name is merged.
            try execute("INSERT OR IGNORE INTO people_rejections SELECT face_id,? FROM people_rejections WHERE person_id=?",[.text(targetID),.text(sourceID)])
            try execute("DELETE FROM people_rejections WHERE person_id=?",[.text(sourceID)])
            try execute("UPDATE people_entities SET merged_into=? WHERE id=?",[.text(targetID),.text(sourceID)])
            try refreshPeopleRecognition()
        }
    }

    func confirmedPeople(versionID: String) throws -> [CatalogPerson] {
        try query(peopleCurrent + "SELECT DISTINCT person_id,person_name FROM current_faces WHERE version_id=? AND origin='human' ORDER BY person_name",[.text(versionID)]) {
            CatalogPerson(id:$0.string(0),name:$0.string(1))
        }
    }
}

enum CatalogPeopleCommand {
    static func runIfRequested() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard ["--import-people","--export-people-gallery","--export-people-foundation","--import-people-foundation"].contains(args.first) else { return }
        do {
            guard args.count == 2 || args.count == 4 && args[2] == "--catalog" else { throw LibraryDataError(message:"用法：--import-people JSON [--catalog 本机数据库]") }
            if args.first == "--export-people-foundation" {
                let database = try CatalogDatabase(url:args.count == 4 ? URL(fileURLWithPath:args[3]) : CatalogDatabase.defaultURL)
                let gallery = try database.peopleFoundationGallery()
                let encoder = JSONEncoder();encoder.outputFormatting = [.sortedKeys]
                try encoder.encode(gallery).write(to:URL(fileURLWithPath:args[1]),options:.atomic)
                try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:args[1])
                print("Exported \(gallery.references.count) trusted person references.");exit(EXIT_SUCCESS)
            }
            if args.first == "--import-people-foundation" {
                let file = URL(fileURLWithPath:args[1])
                guard (try file.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max) <= 256*1024*1024 else { throw LibraryDataError(message:"人物结果文件过大。") }
                let envelope = try JSONDecoder().decode(CatalogPeopleFoundationEnvelope.self,from:Data(contentsOf:file))
                let database = try CatalogDatabase(url:args.count == 4 ? URL(fileURLWithPath:args[3]) : CatalogDatabase.defaultURL)
                try database.ingestPeopleFoundation(envelope)
                print("Imported model \(envelope.model.id), \(envelope.faces.count) faces; ready for review.");exit(EXIT_SUCCESS)
            }
            if args.first == "--export-people-gallery" {
                let database = try CatalogDatabase(url:args.count == 4 ? URL(fileURLWithPath:args[3]) : CatalogDatabase.defaultURL)
                let gallery = try database.peopleGallery()
                let encoder = JSONEncoder();encoder.outputFormatting = [.sortedKeys]
                let target = URL(fileURLWithPath:args[1]);try encoder.encode(gallery).write(to:target,options:.atomic)
                try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:target.path)
                print("Exported \(gallery.exemplars.count) human-confirmed references; \(gallery.visitedVersionIDs.count) visited image versions.")
                exit(EXIT_SUCCESS)
            }
            let file = URL(fileURLWithPath:args[1])
            guard (try file.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max) <= 128*1024*1024 else {
                throw LibraryDataError(message:"请将人物批次限制在 128 MiB 内。")
            }
            let envelope = try JSONDecoder().decode(CatalogPeopleEnvelope.self,from:Data(contentsOf:file))
            let database = try CatalogDatabase(url:args.count == 4 ? URL(fileURLWithPath:args[3]) : CatalogDatabase.defaultURL)
            try database.ingestPeople(envelope)
            print("Imported \(envelope.faces.count) faces from \(envelope.processedVersionIDs.count) images; awaiting human labels.")
            exit(EXIT_SUCCESS)
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8));exit(EXIT_FAILURE)
        }
    }
}
