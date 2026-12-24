import Foundation
import AVFoundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import Darwin

struct CatalogFileIdentity: Equatable {
    let bytes: Int64
    let modifiedMS: Int64
    let digest: String

    var signature: String { "\(bytes)|\(modifiedMS)|\(digest)" }

    static func read(_ url: URL) throws -> Self {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var before = stat()
        guard fstat(fd, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG, before.st_size >= 0 else {
            throw LibraryDataError(message: "素材不是可读取的普通文件。")
        }
        let size = Int64(before.st_size)
        let block: Int64 = 65536
        var hash = SHA256()
        func readBlock(_ length: Int64) throws {
            var remaining = Int(length)
            while remaining > 0 {
                guard let data = try file.read(upToCount: remaining), !data.isEmpty else {
                    throw LibraryDataError(message: "读取过程中素材发生了变化，请稍后重试。")
                }
                hash.update(data: data)
                remaining -= data.count
            }
        }
        try readBlock(min(size, block))
        if size > block {
            let start = max(block, size - block)
            try file.seek(toOffset: UInt64(start))
            try readBlock(size - start)
        }
        var after = stat()
        guard fstat(fd, &after) == 0, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else {
            throw LibraryDataError(message: "素材正在写入，请稍后重试。")
        }
        return Self(bytes: size, modifiedMS: Int64(before.st_mtimespec.tv_sec) * 1000 + Int64(before.st_mtimespec.tv_nsec / 1_000_000),
                    digest: hash.finalize().map { String(format: "%02x", $0) }.joined())
    }
}

extension CatalogAsset {
    func matchesCurrentFile() -> Bool {
        guard CatalogDatabase.validRelative(relativePath),
              url.standardizedFileURL.path == url.resolvingSymlinksInPath().standardizedFileURL.path,
              let stamp = try? CatalogFileIdentity.read(url) else { return false }
        return stamp.bytes == byteSize && stamp.modifiedMS == modifiedAtMS && stamp.digest == sampleDigest
    }
}

struct CatalogMetadata {
    var width: Int?
    var height: Int?
    var duration: Double?
    var date: Date?
    var day: String?
    var latitude: Double?
    var longitude: Double?
    var thumbnail: URL?

    static func read(url: URL, kind: String, cache: URL?) -> Self {
        var value = Self()
        let image: CGImage?
        if kind == "image" {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return value }
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
            value.width = props[kCGImagePropertyPixelWidth] as? Int
            value.height = props[kCGImagePropertyPixelHeight] as? Int
            if (5...8).contains(props[kCGImagePropertyOrientation] as? Int ?? 1) {
                let w = value.width; value.width = value.height; value.height = w
            }
            if let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any],
               let lat = gps[kCGImagePropertyGPSLatitude] as? Double, let lon = gps[kCGImagePropertyGPSLongitude] as? Double,
               let latRef = gps[kCGImagePropertyGPSLatitudeRef] as? String, let lonRef = gps[kCGImagePropertyGPSLongitudeRef] as? String,
               ["N","S"].contains(latRef), ["E","W"].contains(lonRef), abs(lat) <= 90, abs(lon) <= 180 {
                value.latitude = abs(lat) * (latRef == "S" ? -1 : 1)
                value.longitude = abs(lon) * (lonRef == "W" ? -1 : 1)
            }
            if let exif = props[kCGImagePropertyExifDictionary] as? [String: Any],
               let stamp = exif["DateTimeOriginal"] as? String, stamp.count >= 10 {
                let day = stamp.prefix(10).replacingOccurrences(of: ":", with: "-")
                if MediaSpaceCaptureTime.validDay(day) {
                    value.day = day
                    if let offset = exif["OffsetTimeOriginal"] as? String {
                        value.date = ISO8601DateFormatter().date(from: day + stamp.dropFirst(10).replacingOccurrences(of: " ", with: "T") + offset)
                    }
                }
            }
            image = cache.flatMap { _ in CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceThumbnailMaxPixelSize: 384,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceCreateThumbnailFromImageAlways: true
            ] as CFDictionary) }
        } else {
            let asset = AVURLAsset(url: url)
            let duration = CMTimeGetSeconds(asset.duration)
            if duration.isFinite && duration > 0 { value.duration = duration }
            if let video = asset.tracks(withMediaType: .video).first {
                let size = video.naturalSize.applying(video.preferredTransform)
                if size.width.isFinite, size.height.isFinite, abs(size.width) >= 1, abs(size.height) >= 1 {
                    value.width = Int(abs(size.width).rounded())
                    value.height = Int(abs(size.height).rounded())
                }
            }
            if let stamp = asset.creationDate {
                value.date = stamp.dateValue
                if let raw = stamp.stringValue, raw.count >= 10, MediaSpaceCaptureTime.validDay(String(raw.prefix(10))) {
                    value.day = String(raw.prefix(10))
                } else if let date = value.date {
                    value.day = String(ISO8601DateFormatter().string(from: date).prefix(10))
                }
            }
            if let location = asset.metadata.first(where: { $0.identifier == .quickTimeMetadataLocationISO6709 })?.stringValue {
                let matches = location.matches(of: #/([+-][0-9]+(?:\.[0-9]+)?)([+-][0-9]+(?:\.[0-9]+)?)/#)
                if let hit = matches.first, let lat = Double(hit.1), let lon = Double(hit.2), abs(lat) <= 90, abs(lon) <= 180 {
                    value.latitude = lat; value.longitude = lon
                }
            }
            if cache != nil {
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 384, height: 384)
                image = try? generator.copyCGImage(at: CMTime(seconds: min(0.5, (value.duration ?? 0) / 2), preferredTimescale: 600), actualTime: nil)
            } else { image = nil }
        }
        if let image, let cache {
            let bytes = NSMutableData()
            if let dest = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.76] as CFDictionary)
                if CGImageDestinationFinalize(dest), (try? (bytes as Data).write(to: cache, options: .atomic)) != nil {
                    value.thumbnail = cache
                }
            }
        }
        return value
    }
}
