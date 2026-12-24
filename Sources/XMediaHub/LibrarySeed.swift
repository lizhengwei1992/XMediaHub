import Foundation

enum LibrarySeed {
    static let dimensions: [LibraryDimension] = [
        .init(id: "summary.short", name: "内容摘要", valueType: "text", schemaVersion: 1, icon: "text.alignleft"),
        .init(id: "description.visual", name: "画面描述", valueType: "text", schemaVersion: 1, icon: "eye"),
        .init(id: "scene.environment", name: "场景", valueType: "object", schemaVersion: 1, icon: "mountain.2"),
        .init(id: "speech.transcript", name: "语音转录", valueType: "text", schemaVersion: 1, icon: "waveform"),
        .init(id: "quality.stability", name: "画面稳定度", valueType: "object", schemaVersion: 1, icon: "viewfinder")
    ]
    static func empty(name: String = "我的素材资料库") -> LibrarySnapshot {
        var s = LibrarySnapshot(id: UUID().uuidString, name: name)
        s.dimensions = dimensions
        s.collections = [.init(id: UUID().uuidString, name: "灵感选集", revision: 1)]
        return s
    }
    static func make(at libraryURL: URL) -> LibrarySnapshot {
        var s = empty(name: "山海之间 · 示例资料库")
        let sourceID = UUID().uuidString
        s.sources = [.init(id: sourceID, name: "演示素材 · 本机生成", kind: "example", rootPath: libraryURL.appendingPathComponent("Example Media").path)]
        let descriptions: [(String,String,String)] = [
            ("海岸晨光", "video", "示例内容：晨光下的海岸，远处层叠山峦与平静海面。适合展示风景观察与时间区间。"),
            ("山间慢行", "video", "示例内容：山间步道与清晨光线，适合整理旅行镜头。"),
            ("日落的形状", "image", "示例内容：暖色天空、山的轮廓与水面的几何构图。"),
            ("沿海公路", "video", "示例内容：沿海旅行的流动视角，适合建立主题候选集合。"),
            ("旅途随记", "audio", "示例内容：一次旅行的语音随记，用于展示音频区间和转录。"),
            ("远山与海", "image", "示例内容：山、海与天空组成的画面，适合作为构图参考。")
        ]
        let now = Date(timeIntervalSince1970: 1795996800)
        for (index, tuple) in descriptions.enumerated() {
            let (name, kind, description) = tuple
            let aid = UUID().uuidString, vid = UUID().uuidString
            let duration: Int64? = kind == "image" ? nil : (kind == "audio" ? 8000 : 12000)
            s.assets.append(.init(id: aid, name: name, kind: kind, currentVersionID: vid, isExample: true))
            s.versions.append(.init(id: vid, assetID: aid, revision: 1, durationMS: duration, width: kind == "audio" ? 0 : 960, height: kind == "audio" ? 0 : 540, byteSize: 0, fingerprint: nil, fingerprintMethod: "synthetic-example; not source identity verification"))
            s.locations.append(.init(id: UUID().uuidString, versionID: vid, sourceID: sourceID, relativePath: kind == "video" ? "video.mov" : kind == "image" ? "image.png" : "audio.wav", available: true))
            let whole = LibraryTarget(id: UUID().uuidString, versionID: vid, kind: "whole", startMS: nil, endMS: nil)
            let interval = LibraryTarget(id: UUID().uuidString, versionID: vid, kind: "interval", startMS: 1000, endMS: min(duration ?? 6000, 6000))
            s.targets.append(whole)
            if duration != nil { s.targets.append(interval) }
            for dimension in dimensions where (kind != "audio" || ["summary.short","speech.transcript"].contains(dimension.id)) && (kind != "image" || dimension.id != "speech.transcript") {
                let count = index == 0 && dimension.id == "description.visual" ? 2 : 1
                for revision in 1...count {
                    let runID = UUID().uuidString, resultID = UUID().uuidString
                    let target = dimension.id == "summary.short" || kind == "image" ? whole : interval
                    let date = now.addingTimeInterval(Double(index * 100 + revision))
                    s.runs.append(.init(id: runID, versionID: vid, recipeID: "example.\(dimension.id).v\(revision)", model: "示例观察 \(revision)", provenance: "example", state: "succeeded", createdAt: date))
                    s.resultSets.append(.init(id: resultID, runID: runID, dimensionID: dimension.id, label: revision == 1 ? "初次观察 · 示例" : "补充描述 · 示例", createdAt: date))
                    var text = description
                    if dimension.id == "description.visual" { text = revision == 1 ? "示例：画面中有远山、海面与暖色天空。此记录仅对应示例采样窗口。" : "示例：山峦构成画面层次，天空与海面留有较多空间，可作为旅行开场的构图参考。新增描述保留初次观察。" }
                    if dimension.id == "scene.environment" { text = "海岸 · 远山 · 户外自然景观（示例）" }
                    if dimension.id == "speech.transcript" { text = "“想把这一刻留下来，下次再回到这里。”（预置转录示例，并非所播放合成音频的识别结果）" }
                    if dimension.id == "quality.stability" { text = "示例评价：画面稳定。未运行实际检测，不代表素材实测结果。" }
                    let jsonObject: Any = dimension.valueType == "text" ? text : ["label": text, "example": true]
                    let value = String(decoding: try! JSONSerialization.data(withJSONObject: jsonObject, options: [.fragmentsAllowed,.sortedKeys]), as: UTF8.self)
                    s.observations.append(.init(id: UUID().uuidString, resultSetID: resultID, targetID: target.id, text: text, valueJSON: value))
                    let samples: [Int64] = duration != nil && dimension.id != "speech.transcript" ? [1500,4500] : []
                    let coverageTarget = duration == nil ? whole : interval
                    s.coverage.append(.init(id: UUID().uuidString, resultSetID: resultID, targetID: coverageTarget.id, mode: dimension.id == "speech.transcript" ? "supplied_example" : samples.isEmpty ? "supplied_example" : "sampled_frames", sampleMS: samples, status: "supplied_example", explanation: "预置示例元数据，未调用 AI。\(samples.isEmpty ? "用于演示数据关联。" : "示意在 01.5 秒、04.5 秒观察；不能代表完整连续内容。")"))
                    if revision == count { s.preferences.append(.init(versionID: vid, dimensionID: dimension.id, resultSetID: resultID)) }
                }
            }
        }
        return s
    }
}
