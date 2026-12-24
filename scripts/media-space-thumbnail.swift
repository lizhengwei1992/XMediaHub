// Read one source image and write one new sRGB JPEG into an isolated SMB experiment.
// No Vision, CoreML, content analysis or original-image metadata write operation.
import AppKit
import ImageIO
import UniformTypeIdentifiers
import Foundation
import CryptoKit
import Darwin

func filesystem(_ url: URL) -> String {
    var value = statfs()
    guard statfs(url.path, &value) == 0 else { return "unknown" }
    return withUnsafePointer(to: &value.f_fstypename) { $0.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) } }
}
func fileSignature(_ url: URL) throws -> String {
    var value = stat()
    guard lstat(url.path, &value) == 0, (value.st_mode & S_IFMT) == S_IFREG else { throw NSError(domain: "source.regularFile", code: 1) }
    return "\(value.st_size):\(value.st_mtimespec.tv_sec):\(value.st_mtimespec.tv_nsec):\(value.st_ino)"
}
do {
    if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--prepare-output" {
        let output = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL
        var existing = output
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" { existing.deleteLastPathComponent() }
        guard output.path.contains("/xmediahub/experiments/"), existing.resolvingSymlinksInPath().path == existing.path,
              filesystem(existing) == "smbfs" else { throw NSError(domain: "unsafe.output", code: 1) }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        guard filesystem(output) == "smbfs" else { throw NSError(domain: "output.not.smb", code: 1) }
        print("{\"status\":\"ready\"}")
        exit(0)
    }
    guard CommandLine.arguments.count == 4 else { throw NSError(domain: "usage.source.output.root", code: 1) }
    let source = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
    let output = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL
    let root = URL(fileURLWithPath: CommandLine.arguments[3]).resolvingSymlinksInPath()
    let resolvedSource = source.resolvingSymlinksInPath()
    let directory = output.deletingLastPathComponent().resolvingSymlinksInPath()
    guard source.path == resolvedSource.path, source.path.hasPrefix(root.path + "/"),
          directory.path.contains("/xmediahub/experiments/"), filesystem(directory) == "smbfs",
          output.path == directory.appendingPathComponent(output.lastPathComponent).path,
          output.path != source.path, !FileManager.default.fileExists(atPath: output.path) else {
        throw NSError(domain: "unsafe.path.or.existing.output", code: 1)
    }
    let before = try fileSignature(source)
    guard let input = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
          let image = CGImageSourceCreateThumbnailAtIndex(input, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 768,
            kCGImageSourceShouldCacheImmediately: true
          ] as CFDictionary),
          let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { throw NSError(domain: "image.decode", code: 1) }
    context.setFillColor(NSColor.black.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let data = NSMutableData()
    guard let rendered = context.makeImage(), let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
        throw NSError(domain: "image.encode", code: 1)
    }
    CGImageDestinationAddImage(destination, rendered, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
    guard CGImageDestinationFinalize(destination), try fileSignature(source) == before else { throw NSError(domain: "encode.or.source.changed", code: 1) }
    try (data as Data).write(to: output, options: .withoutOverwriting)
    let report: [String: Any] = ["status": "completed", "path": output.path, "width": image.width, "height": image.height,
        "sha256": SHA256.hash(data: data as Data).map { String(format: "%02x", $0) }.joined(),
        "recipe": "imageio-index0-oriented-srgb-8bit-jpeg768-q82-v1", "sourceStatUnchanged": true,
        "limitation": "First image only; display thumbnail, not full HDR/depth/motion preservation", "os": ProcessInfo.processInfo.operatingSystemVersionString]
    print(String(data: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), encoding: .utf8)!)
} catch {
    fputs("\(error)\n", stderr)
    exit(1)
}
