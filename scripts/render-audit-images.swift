// Normalize orientation and render sRGB previews directly into an isolated NAS output folder.
import AppKit
import ImageIO
import UniformTypeIdentifiers
import CryptoKit
import Darwin
func fingerprint(_ url:URL) throws -> String {
 var before=stat(), after=stat()
 guard stat(url.path,&before)==0 else {throw NSError(domain:"input.stat",code:1)}
 let nanos=Int64(before.st_mtimespec.tv_sec)*1_000_000_000+Int64(before.st_mtimespec.tv_nsec)
 var h=SHA256();h.update(data:Data("\(before.st_size):\(nanos)".utf8))
 let f=try FileHandle(forReadingFrom:url);defer{try? f.close()}
 h.update(data:try f.read(upToCount:65536) ?? Data())
 if before.st_size>65536 {try f.seek(toOffset:UInt64(before.st_size-65536));h.update(data:try f.read(upToCount:65536) ?? Data())}
 guard stat(url.path,&after)==0,before.st_size==after.st_size,before.st_mtimespec.tv_sec==after.st_mtimespec.tv_sec,before.st_mtimespec.tv_nsec==after.st_mtimespec.tv_nsec else {throw NSError(domain:"input.changed",code:1)}
 return h.finalize().map{String(format:"%02x",$0)}.joined()
}
func filesystem(_ url:URL) -> String {
 var info=statfs();guard statfs(url.path,&info)==0 else{return "unknown"}
 return withUnsafePointer(to:&info.f_fstypename) {$0.withMemoryRebound(to:CChar.self,capacity:16){String(cString:$0)}}
}
struct Manifest: Decodable { let roots:[String]; let samples:[Sample] }
struct Sample:Decodable { let id:String; let root_index:Int; let relative_path:String }
guard CommandLine.arguments.count==3 else {exit(2)}
let manifest=try JSONDecoder().decode(Manifest.self,from:Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1])))
let out=URL(fileURLWithPath:CommandLine.arguments[2]).resolvingSymlinksInPath()
let canonicalRoots=manifest.roots.map{URL(fileURLWithPath:$0).resolvingSymlinksInPath().path}
var existing=out
while !FileManager.default.fileExists(atPath:existing.path),existing.path != "/" {existing.deleteLastPathComponent()}
guard filesystem(existing)=="smbfs", !canonicalRoots.contains(where:{out.path == $0 || out.path.hasPrefix($0+"/")}) else {fatalError("Use an isolated SMB output folder outside source roots")}
try FileManager.default.createDirectory(at:out,withIntermediateDirectories:true)
var records:[[String:Any]]=[]
for s in manifest.samples {
 do {
  guard s.id.range(of:"^[a-zA-Z0-9_-]+$",options:.regularExpression) != nil, manifest.roots.indices.contains(s.root_index) else {throw NSError(domain:"invalid manifest",code:1)}
  let root=URL(fileURLWithPath:manifest.roots[s.root_index]).resolvingSymlinksInPath()
  let src=root.appendingPathComponent(s.relative_path).resolvingSymlinksInPath()
  guard src.path.hasPrefix(root.path+"/") else {throw NSError(domain:"path escape",code:1)}
  let sourceDigest=try fingerprint(src)
  guard let source=CGImageSourceCreateWithURL(src as CFURL,nil), let im=CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:1280] as CFDictionary),
        let context=CGContext(data:nil,width:im.width,height:im.height,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else {throw NSError(domain:"decode",code:1)}
  context.draw(im,in:CGRect(x:0,y:0,width:im.width,height:im.height))
  let data=NSMutableData();let dest=CGImageDestinationCreateWithData(data,UTType.jpeg.identifier as CFString,1,nil)!
  CGImageDestinationAddImage(dest,context.makeImage()!,[kCGImageDestinationLossyCompressionQuality:0.88] as CFDictionary)
  guard CGImageDestinationFinalize(dest) else {throw NSError(domain:"encode",code:1)}
  guard try fingerprint(src)==sourceDigest else {throw NSError(domain:"input.changed",code:1)}
  let url=out.appendingPathComponent(s.id+".jpg"); try (data as Data).write(to:url,options:.withoutOverwriting)
  let digest=SHA256.hash(data:data as Data).map{String(format:"%02x",$0)}.joined()
  records.append(["id":s.id,"status":"completed","path":url.path,"width":im.width,"height":im.height,"sha256":digest,"derivative_sha256":digest,"source_fingerprint":sourceDigest,"input_unchanged":true,"recipe_version":"imageio-srgb-preview-v2","os":ProcessInfo.processInfo.operatingSystemVersionString,"transform":"ImageIO thumbnail index0, orientation applied, sRGB 8-bit JPEG, max1280; not original HDR/depth"])
 } catch { records.append(["id":s.id,"status":"failed","error":error.localizedDescription]) }
}
try JSONSerialization.data(withJSONObject:records,options:[.prettyPrinted,.sortedKeys]).write(to:out.appendingPathComponent("render-manifest.json"),options:.withoutOverwriting)
print("Rendered",records.filter{$0["status"] as? String == "completed"}.count,"of",records.count)
