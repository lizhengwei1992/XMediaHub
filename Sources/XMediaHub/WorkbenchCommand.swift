import Foundation
import Darwin

/// Uses the same catalog and read-only scanner as the folder picker. Requiring
/// both paths makes a batch import's recursive scope explicit at the call site.
enum WorkbenchCommand {
    static func runIfRequested() {
        CatalogPlacesCommand.runIfRequested()
        CatalogPeopleCommand.runIfRequested()
        CatalogEvidenceCommand.runIfRequested()
        let args = Array(CommandLine.arguments.dropFirst())
        guard ["--index-scope","--index-images","--index-videos"].contains(args.first) else { return }
        do {
            guard args.count == 3 || args.count == 5 && args[3] == "--catalog",
                  args[1].hasPrefix("/"), !args[2].hasPrefix("/"), !args[2].isEmpty else {
                throw HubError.message("用法：--index-scope 源根目录 相对子目录 [--catalog 本机索引路径]；整个源用 .")
            }
            let database = try CatalogDatabase(url:args.count == 5 ? URL(fileURLWithPath:args[4]) : CatalogDatabase.defaultURL)
            let source = try database.addSource(root:URL(fileURLWithPath:args[1]))
            let mediaKind = args.first == "--index-images" ? "image" : args.first == "--index-videos" ? "video" : nil
            let report = try database.scan(sourceID:source.id,relativeFolder:args[2] == "." ? "" : args[2],mediaKind:mediaKind)
            let data = try JSONEncoder().encode(report)
            print(String(decoding:data,as:UTF8.self))
            exit(EXIT_SUCCESS)
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(EXIT_FAILURE)
        }
    }
}
