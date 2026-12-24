import AppKit
import AVFoundation
import CoreVideo

/// Generated demonstration footage. These are illustrations, never user media or AI evidence.
enum DemoMediaFactory {
    static func prepare(at directory: URL) async throws -> [String: URL] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let still = directory.appendingPathComponent("image.png")
        let movie = directory.appendingPathComponent("video.mov")
        let sound = directory.appendingPathComponent("audio.wav")
        if !FileManager.default.fileExists(atPath: still.path) {
            let picture = frame(phase: 0)
            let rep = NSBitmapImageRep(cgImage: picture)
            guard let png = rep.representation(using: .png, properties: [:]) else { throw HubError.message("无法生成示例图片") }
            try png.write(to: still, options: .atomic)
        }
        if !FileManager.default.fileExists(atPath: sound.path) { try wave().write(to: sound, options: .atomic) }
        if !FileManager.default.fileExists(atPath: movie.path) {
            let staging = directory.appendingPathComponent("example-\(UUID().uuidString).mov")
            do {
                try await writeMovie(at: staging)
                try FileManager.default.moveItem(at: staging, to: movie)
            } catch { try? FileManager.default.removeItem(at: staging); throw error }
        }
        return ["video": movie, "image": still, "audio": sound]
    }

    static func frame(phase: Double) -> CGImage {
        let width = 960, height = 540
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let colors = [CGColor(red: 0.87, green: 0.88, blue: 0.76, alpha: 1), CGColor(red: 0.32, green: 0.53, blue: 0.55, alpha: 1)] as CFArray
        let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0, 1])!
        context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 540), end: CGPoint(x: 0, y: 160), options: [])
        context.setFillColor(CGColor(red: 0.99, green: 0.79, blue: 0.43, alpha: 1))
        context.fillEllipse(in: CGRect(x: 650 + phase * 12, y: 335, width: 96, height: 96))
        context.setFillColor(CGColor(red: 0.26, green: 0.48, blue: 0.48, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 960, height: 235))
        for row in 0..<16 {
            let y = 25 + Double(row) * 13
            context.setStrokeColor(CGColor(red: 0.77, green: 0.83, blue: 0.69, alpha: 0.13 + Double(row % 3) * 0.07))
            context.setLineWidth(2)
            context.move(to: CGPoint(x: 120 + sin(Double(row) + phase * 4) * 80, y: y))
            context.addLine(to: CGPoint(x: 920, y: y + 3)); context.strokePath()
        }
        context.setFillColor(CGColor(red: 0.14, green: 0.29, blue: 0.28, alpha: 1))
        context.move(to: .zero); context.addLine(to: CGPoint(x: 0, y: 340))
        context.addCurve(to: CGPoint(x: 400, y: 0), control1: CGPoint(x: 210, y: 220), control2: CGPoint(x: 160, y: 95))
        context.closePath(); context.fillPath()
        context.setFillColor(CGColor(red: 0.78, green: 0.70, blue: 0.49, alpha: 1))
        context.move(to: CGPoint(x: 0, y: 0)); context.addLine(to: CGPoint(x: 0, y: 50))
        context.addCurve(to: CGPoint(x: 960, y: 0), control1: CGPoint(x: 300, y: 110), control2: CGPoint(x: 530, y: 90))
        context.closePath(); context.fillPath()
        // Moving marker makes the synthetic video's playhead objectively observable.
        context.setFillColor(CGColor(red: 0.98, green: 0.92, blue: 0.72, alpha: 1))
        context.fillEllipse(in: CGRect(x: 28 + phase * 885, y: 12, width: 16, height: 16))
        return context.makeImage()!
    }

    private static func writeMovie(at url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 960, AVVideoHeightKey: 540])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB, kCVPixelBufferWidthKey as String: 960, kCVPixelBufferHeightKey as String: 540])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? HubError.message("无法写入示例视频") }
        writer.startSession(atSourceTime: .zero)
        for index in 0..<144 {
            while !input.isReadyForMoreMediaData {
                if writer.status == .failed { throw writer.error ?? HubError.message("示例视频生成失败") }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            var buffer: CVPixelBuffer?
            guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { throw HubError.message("无法生成示例帧") }
            CVPixelBufferLockBaseAddress(buffer, [])
            let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: 960, height: 540, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)!
            context.draw(frame(phase: Double(index) / 143), in: CGRect(x: 0, y: 0, width: 960, height: 540))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: 12)) else { throw writer.error ?? HubError.message("示例帧写入失败") }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? HubError.message("示例视频未完成") }
    }

    private static func wave() -> Data {
        let rate = 22050, count = rate * 8
        var pcm = Data()
        func u16(_ value: UInt16) { var n = value.littleEndian; withUnsafeBytes(of: &n) { pcm.append(contentsOf: $0) } }
        func u32(_ value: UInt32) { var n = value.littleEndian; withUnsafeBytes(of: &n) { pcm.append(contentsOf: $0) } }
        pcm.append(contentsOf: "RIFF".utf8); u32(UInt32(36 + count * 2)); pcm.append(contentsOf: "WAVEfmt ".utf8)
        u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        pcm.append(contentsOf: "data".utf8); u32(UInt32(count * 2))
        for index in 0..<count {
            let t = Double(index) / Double(rate)
            let envelope = min(1, t * 3, (8 - t) * 3)
            let sample = Int16(sin(t * 2 * .pi * 220) * 1500 * envelope)
            u16(UInt16(bitPattern: sample))
        }
        return pcm
    }
}
