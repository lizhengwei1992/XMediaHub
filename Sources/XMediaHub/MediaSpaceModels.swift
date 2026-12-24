import Foundation

/// An independent metadata projection, never a LibrarySnapshot or live catalog import.
struct MediaSpaceManifest: Codable, Equatable {
    let schemaVersion: Int
    let experimentID: String
    let createdAt: String
    let sampleSeed: String
    let requestedCount: Int
    let candidateCount: Int
    let roots: [MediaSpaceSource]
    let items: [MediaSpaceItem]
    var thumbnailRoots: [String]? = nil

    func validate() throws {
        func require(_ value: Bool, _ message: String) throws { if !value { throw MediaSpaceError(message) } }
        try require(schemaVersion == 1, "素材空间清单版本暂不支持。")
        try require(!experimentID.isEmpty && !createdAt.isEmpty && !sampleSeed.isEmpty, "实验清单身份或采样信息缺失。")
        try require(requestedCount > 0 && candidateCount >= 0 && items.count <= candidateCount && items.count <= requestedCount, "实验清单的素材数量无效。")
        try require(Set(roots.map(\.id)).count == roots.count && roots.allSatisfy { !$0.id.isEmpty && !$0.label.isEmpty }, "来源 ID 为空或重复。")
        try require(Set(items.map(\.id)).count == items.count && items.allSatisfy { !$0.id.isEmpty }, "素材 ID 为空或重复。")
        let rootIDs = Set(roots.map(\.id))
        for root in roots { _ = try MediaSpacePaths.absolute(root.macPath) }
        for root in thumbnailRoots ?? [] { _ = try MediaSpacePaths.absolute(root) }
        for item in items {
            try require(rootIDs.contains(item.sourceID), "素材引用了未登记的来源。")
            _ = try MediaSpacePaths.relative(item.relativePath)
            try require(["image", "video"].contains(item.kind) && !item.filename.isEmpty && !item.format.isEmpty && !item.metadataStatus.isEmpty && item.byteSize >= 0, "素材类型、格式或元数据状态无效。")
            if let width = item.width { try require(width > 0, "素材宽度无效。") }
            if let height = item.height { try require(height > 0, "素材高度无效。") }
            if let duration = item.durationSeconds { try require(duration.isFinite && duration >= 0, "素材时长无效。") }
            if let location = item.location { try require(location.isValid && !location.sourceTag.isEmpty, "素材坐标、定位精度或来源无效。") }
            if let captureTime = item.captureTime { try captureTime.validate() }
            if let thumbnail = item.thumbnailPath {
                let path = try MediaSpacePaths.absolute(thumbnail)
                try require((thumbnailRoots ?? []).contains { MediaSpacePaths.contains(path, root: $0) }, "缩略图路径没有位于已登记的独立派生目录中。")
            }
        }
    }
}
struct MediaSpaceSource: Codable, Identifiable, Equatable {
    let id: String
    let label: String
    let macPath: String
}
struct MediaSpaceItem: Codable, Identifiable, Equatable {
    let id: String
    let sourceID: String
    let relativePath: String
    let kind: String
    let filename: String
    let byteSize: Int64
    let format: String
    var captureTime: MediaSpaceCaptureTime? = nil
    var location: MediaSpaceLocation? = nil
    var width: Int? = nil
    var height: Int? = nil
    var durationSeconds: Double? = nil
    var thumbnailPath: String? = nil
    let metadataStatus: String
    var error: String? = nil

    var kindLabel: String { kind == "video" ? "视频" : "照片" }
    var durationLabel: String {
        guard kind == "video" else { return "静态图片" }
        guard let durationSeconds, durationSeconds.isFinite && durationSeconds >= 0 else { return "时长未知" }
        // Rendering does not add precision absent from the display's whole-second scale.
        let seconds = Int(min(durationSeconds, Double(Int.max / 2)))
        return seconds >= 3600 ? String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) : String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
    var byteSizeLabel: String { ByteCountFormatter.string(fromByteCount: byteSize, countStyle: .file) }
    var captureLabel: String { captureTime?.displayLabel ?? "拍摄时间未知" }
    var dayKey: String? { captureTime?.dayKey }
    /// Calendar sorting never fabricates UTC from wall time, or midnight from a date-only tag.
    var localSortKey: String {
        guard let day = dayKey else { return "~" + filename + id }
        return day + "|" + (captureTime?.clockSortKey ?? "~") + "|" + filename + "|" + id
    }
}
struct MediaSpaceCaptureTime: Codable, Equatable {
    let raw: String
    var localDate: String? = nil
    var localDateTime: String? = nil
    let timezoneStatus: String
    var offsetMinutes: Int? = nil
    let sourceTag: String
    let precision: String

    var dayKey: String? {
        guard ["day", "minute", "second", "subsecond"].contains(precision) else { return nil }
        let candidate = localDate ?? localDateTime.map { String($0.prefix(10)) }
        return candidate.flatMap { Self.validDay($0) ? $0 : nil }
    }
    var clockSortKey: String? {
        guard ["minute", "second", "subsecond"].contains(precision), let localDateTime else { return nil }
        return String(localDateTime.dropFirst(11))
    }
    var displayLabel: String {
        if precision == "day", let dayKey { return dayKey + " · 仅日期" }
        if let localDateTime, ["minute", "second", "subsecond"].contains(precision) { return localDateTime.replacingOccurrences(of: "T", with: " ") }
        if let localDate { return localDate + " · " + precisionLabel }
        return raw + " · " + precisionLabel
    }
    var precisionLabel: String {
        switch precision { case "year": return "仅年份"; case "month": return "仅年月"; case "day": return "仅日期"; case "minute": return "精确到分"; case "second": return "精确到秒"; case "subsecond": return "含亚秒"; default: return "精度未知" }
    }
    var timezoneLabel: String {
        let inferred = timezoneStatus == "inferred"
        guard ["known_offset", "explicit_offset", "inferred"].contains(timezoneStatus), let offsetMinutes else { return "时区未知" }
        let sign = offsetMinutes < 0 ? "−" : "+", magnitude = abs(offsetMinutes)
        return String(format: "UTC%@%02d:%02d", sign, magnitude / 60, magnitude % 60) + (inferred ? " · 推断" : "")
    }
    func validate() throws {
        guard !raw.isEmpty && !sourceTag.isEmpty && !timezoneStatus.isEmpty && ["year", "month", "day", "minute", "second", "subsecond", "unknown"].contains(precision) else { throw MediaSpaceError("拍摄时间来源或精度无效。") }
        if let localDate, !Self.validDay(localDate) { throw MediaSpaceError("拍摄日期不是有效的 YYYY-MM-DD 日期。") }
        if let value = localDateTime {
            guard ["minute", "second", "subsecond"].contains(precision), value.range(of: "^\\d{4}-\\d{2}-\\d{2}[T ]\\d{2}:\\d{2}(?::\\d{2}(?:\\.\\d+)?)?$", options: .regularExpression) != nil, Self.validDay(String(value.prefix(10))) else { throw MediaSpaceError("本地拍摄时间格式或精度不一致。") }
            let pieces = value.dropFirst(11).split(separator: ":")
            guard let hour = Int(pieces[0]), let minute = Int(pieces[1]), (0...23).contains(hour), (0...59).contains(minute) else { throw MediaSpaceError("本地拍摄时刻无效。") }
            if pieces.count > 2, let second = Double(pieces[2]), !(0..<60).contains(second) { throw MediaSpaceError("本地拍摄秒数无效。") }
            if let localDate, String(value.prefix(10)) != localDate { throw MediaSpaceError("拍摄日期与本地时刻不一致。") }
        }
        if let offsetMinutes {
            guard (-840...840).contains(offsetMinutes) && ["known_offset", "explicit_offset", "inferred"].contains(timezoneStatus) else { throw MediaSpaceError("未知时区不能带确定偏移，或偏移超出范围。") }
        }
        if ["known_offset", "explicit_offset", "inferred"].contains(timezoneStatus), offsetMinutes == nil { throw MediaSpaceError("已知或推断时区缺少偏移。") }
        if ["year", "month", "unknown"].contains(precision), localDate != nil { throw MediaSpaceError("不完整日期不能伪装成精确的一天。") }
    }
    static func validDay(_ value: String) -> Bool {
        guard value.range(of: "^\\d{4}-\\d{2}-\\d{2}$", options: .regularExpression) != nil else { return false }
        let p = value.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3, (1...9999).contains(p[0]), (1...12).contains(p[1]), (1...31).contains(p[2]) else { return false }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let parts = DateComponents(year: p[0], month: p[1], day: p[2])
        guard let date = calendar.date(from: parts) else { return false }
        let roundtrip = calendar.dateComponents([.year, .month, .day], from: date)
        return roundtrip.year == p[0] && roundtrip.month == p[1] && roundtrip.day == p[2]
    }
}
struct MediaSpaceLocation: Codable, Equatable {
    let latitude: Double
    let longitude: Double
    var altitudeM: Double? = nil
    var accuracyM: Double? = nil
    var datum: String? = nil
    let sourceTag: String
    var isValid: Bool {
        latitude.isFinite && longitude.isFinite && (-90...90).contains(latitude) && (-180...180).contains(longitude)
        && altitudeM.map(\.isFinite) != false && accuracyM.map { $0.isFinite && $0 >= 0 } != false
    }
    /// (0, 0) is mathematically valid, but may be a camera placeholder. Preserve
    /// the evidence and defer plotting until reviewed; this is not an invalidity claim.
    var isMappable: Bool { isValid && !(latitude == 0 && longitude == 0) }
    var hasDeclaredDatum: Bool {
        guard let datum else { return false }
        return !datum.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !["unknown", "unspecified"].contains(datum.lowercased())
    }
    var datumLabel: String { hasDeclaredDatum ? datum! : "坐标基准未声明" }
}
struct MediaSpaceDayGroup: Identifiable, Equatable {
    let id: String
    let date: String?
    let title: String
    let items: [MediaSpaceItem]
}
struct MediaSpaceError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum MediaSpacePaths {
    /// Lexical validation only: manifest loading does not stat or enumerate media roots.
    static func absolute(_ value: String) throws -> String {
        guard value.hasPrefix("/"), value != "/", !value.contains("\\"), !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains), !value.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { throw MediaSpaceError("清单路径必须是完整、无跳转的绝对路径。") }
        return "/" + value.split(separator: "/").joined(separator: "/")
    }
    static func relative(_ value: String) throws -> String {
        guard !value.isEmpty, !value.hasPrefix("/"), !value.contains("\\"), !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains), !value.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { throw MediaSpaceError("素材相对路径越过了来源根目录。") }
        return value
    }
    static func contains(_ path: String, root: String) -> Bool {
        guard let path = try? absolute(path), let root = try? absolute(root) else { return false }
        return path.hasPrefix(root + "/")
    }
}
