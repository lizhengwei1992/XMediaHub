import Foundation

// Schema demo v3. IDs identify user data; paths only locate media.
struct LibraryAsset: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    let kind: String
    var currentVersionID: String
    var isExample: Bool
}
struct LibraryVersion: Codable, Identifiable, Equatable {
    let id: String
    let assetID: String
    let revision: Int
    let durationMS: Int64?
    let width: Int
    let height: Int
    let byteSize: Int64
    let fingerprint: String?
    let fingerprintMethod: String
}
struct LibrarySource: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    let kind: String
    var rootPath: String
}
struct LibraryLocation: Codable, Identifiable, Equatable {
    let id: String
    let versionID: String
    let sourceID: String
    var relativePath: String
    var available: Bool
}
struct LibraryTarget: Codable, Identifiable, Equatable {
    let id: String
    let versionID: String
    let kind: String // whole, point, interval; milliseconds for this demo only
    let startMS: Int64?
    let endMS: Int64?
    var rangeLabel: String {
        guard let startMS else { return "整个素材" }
        if kind == "point" { return Self.time(startMS) }
        return "\(Self.time(startMS)) – \(Self.time(endMS ?? startMS))"
    }
    static func time(_ ms: Int64) -> String {
        let seconds = ms / 1000
        let base = seconds >= 3600
            ? String(format: "%02lld:%02lld:%02lld", seconds / 3600, (seconds / 60) % 60, seconds % 60)
            : String(format: "%02lld:%02lld", seconds / 60, seconds % 60)
        return ms % 1000 == 0 ? base : base + String(format: ".%03lld", ms % 1000)
    }
}
struct LibraryDimension: Codable, Identifiable, Equatable {
    let id: String // stable semantic key
    let name: String
    let valueType: String
    let schemaVersion: Int
    let icon: String
}
struct LibraryAnalysisRun: Codable, Identifiable, Equatable {
    let id: String
    let versionID: String
    let recipeID: String
    let model: String
    let provenance: String // example, manual-import, analysis, legacy
    let state: String
    let createdAt: Date
    var recipeJSON: String? = nil
    var inputDigest: String? = nil
}
struct LibraryResultSet: Codable, Identifiable, Equatable {
    let id: String
    let runID: String
    let dimensionID: String
    let label: String
    let createdAt: Date
}
struct LibraryCoverage: Codable, Identifiable, Equatable {
    let id: String
    let resultSetID: String
    let targetID: String
    let mode: String // sampled_frames, audio_interval, supplied_example
    let sampleMS: [Int64]
    let status: String
    let explanation: String
    var metadataJSON: String? = nil
}
struct LibraryObservation: Codable, Identifiable, Equatable {
    let id: String
    let resultSetID: String
    let targetID: String
    let text: String
    let valueJSON: String
    var metadataJSON: String? = nil
}
struct LibraryPreference: Codable, Identifiable, Equatable {
    var id: String { versionID + ":" + dimensionID }
    let versionID: String
    let dimensionID: String
    var resultSetID: String
}
struct LibraryAnnotation: Codable, Identifiable, Equatable {
    let id: String
    let assetID: String
    let text: String
    let createdAt: Date
    let supersedesID: String?
}
struct LibraryCollection: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    var revision: Int
}
struct LibrarySelection: Codable, Identifiable, Equatable {
    let id: String
    let collectionID: String
    let targetID: String
    let observationID: String?
    let reason: String
    let addedAt: Date
}
struct LibrarySnapshot: Codable, Equatable {
    var id: String
    var name: String
    var schemaVersion: Int = 3
    var assets: [LibraryAsset] = []
    var versions: [LibraryVersion] = []
    var sources: [LibrarySource] = []
    var locations: [LibraryLocation] = []
    var targets: [LibraryTarget] = []
    var dimensions: [LibraryDimension] = []
    var runs: [LibraryAnalysisRun] = []
    var resultSets: [LibraryResultSet] = []
    var coverage: [LibraryCoverage] = []
    var observations: [LibraryObservation] = []
    var preferences: [LibraryPreference] = []
    var annotations: [LibraryAnnotation] = []
    var collections: [LibraryCollection] = []
    var selections: [LibrarySelection] = []
    // Optional so older JSON snapshots continue decoding without manufactured evidence.
    var enrichment: LibraryEnrichment? = nil
}
