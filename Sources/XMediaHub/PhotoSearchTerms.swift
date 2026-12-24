import Foundation
import NaturalLanguage

/// Conservative alternatives for local photo captions. Keep the literal search
/// for paths, names, dates, and anything we can't split without losing detail.
enum PhotoSearchTerms {
    private static let connectors: Set<String> = ["和", "与", "及", "还有", "以及", "有", "在", "的", "正在"]
    private static let equivalents = [
        ["小朋友", "孩子", "儿童", "小孩"], ["自行车", "单车", "脚踏车"],
        ["室外", "户外"], ["日落", "落日", "夕阳"], ["岸边", "岸旁"],
        ["草地", "草坪"], ["群山", "山峦", "山脉"], ["石阶", "石台阶", "石质台阶"],
        ["勺子", "汤匙", "调羹"], ["土豆", "马铃薯"], ["番茄", "西红柿"],
        ["土豆条", "薯条"], ["照片墙", "相片墙"]
    ]
    // Specific descriptions may also satisfy a broader request.
    private static let specific: [String: [String]] = [
        "筷子": ["木筷", "竹筷"], "面条": ["拌面", "汤面", "拉面", "炒面"],
        "台阶": ["石阶", "阶梯"], "小狗": ["幼犬"], "花朵": ["鲜花"]
    ]
    private static let lighting = ["阳光", "日光", "月光", "灯光", "光线", "晨光", "夕阳"]
    private static let atmosphere = Set(lighting + ["蓝天", "星空", "天空", "夜空", "烈日"])

    static func groups(for text: String) -> [[String]] {
        guard text.count <= 80, !text.isEmpty,
              text.unicodeScalars.allSatisfy({ (0x4E00...0x9FFF).contains($0.value) || $0 == " " }),
              !text.contains(where: { "没不无非别或除".contains($0) }) else { return [] }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(.simplifiedChinese)
        let literal = text.split(separator: " ").map(String.init)
        var groups = [[String]]()
        let light = lighting.contains(where: text.contains)
        for part in literal {
            // Separate an atmospheric suffix before tokenization (蓝|天下).
            // Keep spatial constraints on physical objects such as 桥下.
            let prefix = String(part.dropLast())
            let phrase = part.hasSuffix("下") && literal.count > 1 && atmosphere.contains(prefix) ? prefix : part
            tokenizer.string = phrase
            let words = equivalents.contains { $0.contains(phrase) } || specific[phrase] != nil
                ? [phrase] : tokenizer.tokens(for: phrase.startIndex..<phrase.endIndex).map { String(phrase[$0]) }
            guard words.joined() == phrase else { return [] }
            for word in words where !connectors.contains(word) {
                if light && ["穿过", "穿透", "透过"].contains(word) {
                    groups.append(["穿过", "穿透", "透过"])
                    continue
                }
                let variants = equivalents.first { $0.contains(word) } ?? [word]
                groups.append(variants + (specific[word] ?? []))
            }
        }
        guard (1...8).contains(groups.count), groups != literal.map({ [$0] }),
              groups.contains(where: { $0[0].count >= 2 }) else { return [] }
        return groups
    }
}
