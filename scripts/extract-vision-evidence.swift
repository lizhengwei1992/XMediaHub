// Read-only local image evidence. Usage: swift extract-vision-evidence.swift INPUT OUTPUT.json
// Coordinates are normalized to the orientation-corrected image, top-left origin.
import Foundation
import ImageIO
import Vision
import AppKit
import CryptoKit
import Darwin

func fingerprint(_ url:URL) throws -> String {
    var before = stat(), after = stat()
    guard stat(url.path, &before) == 0 else { throw NSError(domain:"input.stat",code:1) }
    let nanos = Int64(before.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(before.st_mtimespec.tv_nsec)
    var hash = SHA256(); hash.update(data:Data("\(before.st_size):\(nanos)".utf8))
    let file = try FileHandle(forReadingFrom:url); defer {try? file.close()}
    hash.update(data:try file.read(upToCount:65536) ?? Data())
    if before.st_size > 65536 {
        try file.seek(toOffset:UInt64(before.st_size - 65536))
        hash.update(data:try file.read(upToCount:65536) ?? Data())
    }
    guard stat(url.path,&after) == 0, before.st_size == after.st_size,
          before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
          before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else {throw NSError(domain:"input.changed",code:1)}
    return hash.finalize().map {String(format:"%02x",$0)}.joined()
}

func box(_ r: CGRect) -> [String:Double] { ["x":r.minX,"y":1-r.maxY,"width":r.width,"height":r.height] }
guard CommandLine.arguments.count == 3 else { fputs("Usage: extract-vision-evidence INPUT OUTPUT.json\n",stderr); exit(2) }
let input = URL(fileURLWithPath:CommandLine.arguments[1]), output = URL(fileURLWithPath:CommandLine.arguments[2])
let began = Date()
var result: [String:Any] = ["format":"xmediahub.vision-audit.v1","source_path":input.path,"producer":"Apple Vision + ImageIO","os":ProcessInfo.processInfo.operatingSystemVersionString,"coordinate_space":"oriented_image_normalized_top_left","image_long_side_limit":1600]
do {
    guard input.resolvingSymlinksInPath() != output.resolvingSymlinksInPath(), !FileManager.default.fileExists(atPath:output.path) else { throw NSError(domain:"readonly.output-exists",code:1) }
    let inputDigest = try fingerprint(input)
    result["input_fingerprint"] = inputDigest
    result["fingerprint_method"] = "sha256:size:mtime_ns:first-last-64KiB; not full content hash"
    guard let source = CGImageSourceCreateWithURL(input as CFURL,nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:1600] as CFDictionary) else { throw NSError(domain:"ImageIO.decode",code:1) }
    result["decoded_size"] = [image.width,image.height]; result["container_image_count"] = CGImageSourceGetCount(source)
    result["decoded_image_index"] = 0
    var auxiliary: [String:Bool] = [:]
    for (label,kind) in [("depth",kCGImageAuxiliaryDataTypeDepth),("disparity",kCGImageAuxiliaryDataTypeDisparity),("portrait_matte",kCGImageAuxiliaryDataTypePortraitEffectsMatte),("hdr_gain_map",kCGImageAuxiliaryDataTypeHDRGainMap)] { auxiliary[label] = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source,0,kind) != nil }
    result["auxiliary_resources"] = auxiliary
    result["auxiliary_probe_semantics"] = "true: ImageIO returned auxiliary info; false: this probe returned none, not proof of absent resource"
    let handler = VNImageRequestHandler(cgImage:image,options:[:])
    let disabled = Set((ProcessInfo.processInfo.environment["XMH_VISION_DISABLE"] ?? "").split(separator:",").map(String.init))
    func run(_ name:String,_ request:VNRequest,_ convert:()->Any) {
        if disabled.contains(name) { result[name] = ["status":"disabled","revision":request.revision]; return }
        do { try handler.perform([request]); result[name] = ["status":"completed","revision":request.revision,"value":convert()] }
        catch { result[name] = ["status":"failed","revision":request.revision,"error":error.localizedDescription] }
    }
    let text=VNRecognizeTextRequest(); text.recognitionLevel = .accurate; text.recognitionLanguages=["zh-Hans","en-US"]; text.usesLanguageCorrection=true
    run("ocr",text) { (text.results ?? []).compactMap { o -> [String:Any]? in guard let t=o.topCandidates(1).first else {return nil};return ["text":t.string,"confidence":t.confidence,"box":box(o.boundingBox)] } }
    let faces=VNDetectFaceLandmarksRequest()
    run("faces",faces) { (faces.results ?? []).map { f -> [String:Any] in
        var landmarks: [String:Any] = [:]
        for (name,region) in [("left_eye",f.landmarks?.leftEye),("right_eye",f.landmarks?.rightEye),("nose",f.landmarks?.nose),("outer_lips",f.landmarks?.outerLips)] { if let region { landmarks[name]=region.normalizedPoints.map { [Double($0.x),Double($0.y)] } } }
        var d:[String:Any] = ["box":box(f.boundingBox),"confidence":f.confidence,"landmarks_face_local_bottom_left":landmarks]
        if let v=f.yaw {d["yaw_radians"]=v}; if let v=f.roll {d["roll_radians"]=v}; if let v=f.pitch {d["pitch_radians"]=v};return d
    } }
    let quality=VNDetectFaceCaptureQualityRequest()
    run("face_capture_quality",quality) { (quality.results ?? []).map { f -> [String:Any] in
        var item:[String:Any] = ["box":box(f.boundingBox)]
        if let score=f.faceCaptureQuality {item["quality"]=score} else {item["quality_status"]="unavailable"}
        return item
    } }
    let classify=VNClassifyImageRequest()
    run("classification",classify) { (classify.results ?? []).prefix(12).map { ["label":$0.identifier,"confidence":$0.confidence] } }
    let body=VNDetectHumanBodyPoseRequest()
    run("body_pose",body) { (body.results ?? []).map { o -> [String:Any] in
        let joints=(try? o.recognizedPoints(.all)) ?? [:]
        return ["confidence":o.confidence,"joints":Dictionary(uniqueKeysWithValues:joints.map { ($0.key.rawValue.rawValue,["x":Double($0.value.location.x),"y":1-Double($0.value.location.y),"confidence":Double($0.value.confidence)]) })]
    } }
    let saliency=VNGenerateAttentionBasedSaliencyImageRequest()
    run("saliency",saliency) { (saliency.results ?? []).flatMap { ($0.salientObjects ?? []).map { ["box":box($0.boundingBox),"confidence":$0.confidence] } } }
    let after = try fingerprint(input)
    result["fingerprint_after"] = after; result["input_unchanged"] = after == inputDigest
    guard after == inputDigest else {throw NSError(domain:"input.changed",code:1)}
    result["status"]="completed"
} catch { result["status"]="failed";result["error"]=error.localizedDescription }
result["elapsed_seconds"]=Date().timeIntervalSince(began)
let data=try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys])
try data.write(to:output,options:.withoutOverwriting)
try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:output.path)
