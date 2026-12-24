import Foundation
import MetalKit
import simd

struct MediaSpaceSpherePoint {
    let item: MediaSpaceItem
    let position: SIMD3<Float>
    let year: String
    let slot: Int
}
struct MediaSpaceSphereHit {
    let id: String
    let center: CGPoint
    let diameter: CGFloat
    let depth: Float
}
private struct SphereGPUInstance {
    var position: SIMD4<Float>
    var color: SIMD4<Float>
    var info: SIMD4<Float> // texture slice, ready (-1 = dust), selected, size multiplier
}
private struct SphereGPUVertex { var position: SIMD4<Float>; var color: SIMD4<Float> }
private struct SphereGPUUniforms {
    var model: simd_float4x4
    var view: simd_float4x4
    var projection: simd_float4x4
    var viewport: SIMD4<Float> // logical points, zoom, elapsed animation
    var camera: SIMD4<Float> // distance, focal plane, unused, unused
}

/// All scene geometry is genuinely three-dimensional. The GPU transforms sphere
/// meshes, latitude/longitude lines and instanced camera-facing photo quads.
final class MediaSpaceSphereRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let backgroundPipeline: MTLRenderPipelineState
    private let photoPipeline: MTLRenderPipelineState
    private let dustPipeline: MTLRenderPipelineState
    private let shellPipeline: MTLRenderPipelineState
    private let linePipeline: MTLRenderPipelineState
    private let depthWrite: MTLDepthStencilState
    private let depthRead: MTLDepthStencilState
    private let depthOff: MTLDepthStencilState
    private let textureArray: MTLTexture
    private var slotByKey: [String: Int] = [:]
    private var uploaded = Set<Int>()
    private var arrival: [Int: Float] = [:]
    private let epoch = CACurrentMediaTime()
    private(set) var homeSphere = false
    private var photoBuffer: MTLBuffer?
    private var photoInstances: [SphereGPUInstance] = []
    private var shellBuffer: MTLBuffer?
    private var shellCount = 0
    private var lines: MTLBuffer?
    private var lineCount = 0
    private var mesh: MTLBuffer?
    private var meshCount = 0
    private var dust: MTLBuffer?
    private var dustCount = 0
    private var selectedID: String?
    private var lastTime = CACurrentMediaTime()
    private var windowStart = CACurrentMediaTime()
    private var windowFrames = 0
    private(set) var frames: UInt64 = 0
    private(set) var measuredFPS = 0.0
    private(set) var points: [MediaSpaceSpherePoint] = []
    private(set) var hits: [MediaSpaceSphereHit] = []
    private(set) var yearCount = 0
    var orientation = simd_quatf(angle: -0.18, axis: SIMD3<Float>(1, 0, 0)) * simd_quatf(angle: -0.4, axis: SIMD3<Float>(0, 1, 0))
    var autoAngle: Float = 0
    var zoom: Double = 1
    var isPlaying = false
    var onFrame: (() -> Void)?
    private var lastFrameNotification = 0.0
    static let textureSize = 128
    static let textureCapacity = 1024

    init(device: MTLDevice, view: MTKView) throws {
        self.device = device
        guard let queue = device.makeCommandQueue() else { throw MediaSpaceError("无法创建 Metal 命令队列。") }
        self.queue = queue
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        func pipeline(_ vertex: String, _ fragment: String, additive: Bool = false) throws -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: vertex)
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            descriptor.colorAttachments[0].pixelFormat = view.colorPixelFormat
            descriptor.depthAttachmentPixelFormat = .depth32Float
            descriptor.colorAttachments[0].isBlendingEnabled = true
            descriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            descriptor.colorAttachments[0].destinationRGBBlendFactor = additive ? .one : .oneMinusSourceAlpha
            descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
            descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        backgroundPipeline = try pipeline("backgroundVertex", "backgroundFragment")
        photoPipeline = try pipeline("photoVertex", "photoFragment")
        dustPipeline = try pipeline("photoVertex", "photoFragment", additive: true)
        shellPipeline = try pipeline("shellVertex", "shellFragment", additive: true)
        linePipeline = try pipeline("lineVertex", "lineFragment", additive: true)
        func depth(_ compare: MTLCompareFunction, write: Bool) throws -> MTLDepthStencilState {
            let descriptor = MTLDepthStencilDescriptor(); descriptor.depthCompareFunction = compare; descriptor.isDepthWriteEnabled = write
            guard let value = device.makeDepthStencilState(descriptor: descriptor) else { throw MediaSpaceError("无法创建 Metal 深度状态。") }
            return value
        }
        depthWrite = try depth(.lessEqual, write: true)
        depthRead = try depth(.lessEqual, write: false)
        depthOff = try depth(.always, write: false)
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type2DArray; descriptor.pixelFormat = .rgba8Unorm
        descriptor.width = Self.textureSize; descriptor.height = Self.textureSize
        descriptor.arrayLength = Self.textureCapacity
        descriptor.storageMode = .private; descriptor.usage = [.shaderRead]
        guard let array = device.makeTexture(descriptor: descriptor) else { throw MediaSpaceError("无法分配 64 MiB 的照片纹理数组。") }
        textureArray = array
        super.init()
        buildSphereMesh(); buildDust()
    }

    private func buffer<T>(_ values: [T]) -> MTLBuffer? {
        guard !values.isEmpty else { return nil }
        return values.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }
    }
    func setItems(_ items: [MediaSpaceItem], selectedID: String?, homeSphere: Bool = false) throws {
        self.selectedID = selectedID
        self.homeSphere = homeSphere
        let liveKeys = Set(items.map { $0.id + "|" + ($0.thumbnailPath ?? "") })
        for (key, slot) in slotByKey where !liveKeys.contains(key) {
            slotByKey.removeValue(forKey: key)
            uploaded.remove(slot)
            arrival.removeValue(forKey: slot)
        }
        var freeSlots = Array(Set(0..<Self.textureCapacity).subtracting(slotByKey.values).sorted().reversed())
        // Home membership includes undated media and keeps stable positions when a slot changes.
        let grouped = homeSphere ? ["":items] : Dictionary(grouping: items.filter { $0.dayKey != nil }) { String($0.dayKey!.prefix(4)) }
        let years = grouped.keys.sorted(); yearCount = years.count
        var result: [MediaSpaceSpherePoint] = []
        var shells: [SphereGPUInstance] = []
        var wire: [SphereGPUVertex] = []
        for (yearIndex, year) in years.enumerated() {
            let members = homeSphere ? items : (grouped[year] ?? []).sorted { $0.localSortKey < $1.localSortKey }
            let radius: Float = years.count == 1 ? 1 : 0.30 + 0.70 * Float(yearIndex) / Float(years.count - 1)
            let fraction = Float(yearIndex) / Float(max(1, years.count - 1))
            let color = SIMD4<Float>(0.30 + 0.32 * fraction, 0.80 - 0.25 * fraction, 0.94, 0.065)
            shells.append(SphereGPUInstance(position: SIMD4<Float>(0, 0, 0, radius), color: color, info: .zero))
            for (index, item) in members.enumerated() {
                let key = item.id + "|" + (item.thumbnailPath ?? "")
                if slotByKey[key] == nil {
                    guard let slot = freeSlots.popLast() else { throw MediaSpaceError("最多容纳 1024 张 GPU 微缩略图，请缩小素材范围。") }
                    slotByKey[key] = slot
                }
                // Golden-angle sampling is deterministic and covers an actual sphere.
                let y = 1 - 2 * (Float(index) + 0.5) / Float(members.count)
                let horizontal = sqrt(max(0, 1 - y * y))
                let angle = Float(index) * 2.39996323 + Float(yearIndex) * 0.7
                let point = SIMD3<Float>(cos(angle) * horizontal, y, sin(angle) * horizontal) * radius
                result.append(MediaSpaceSpherePoint(item: item, position: point, year: year, slot: slotByKey[key]!))
            }
            // Two sparse great circles per inner shell, three on the outer shell.
            if homeSphere { continue }
            for plane in 0..<(yearIndex == years.count - 1 ? 3 : 2) {
                let twist = Float(yearIndex) * 0.21
                func point(_ angle: Float) -> SIMD3<Float> {
                    let p: SIMD3<Float> = plane == 0 ? SIMD3(cos(angle), sin(angle), 0) :
                        (plane == 1 ? SIMD3(cos(angle), 0, sin(angle)) : SIMD3(0, cos(angle), sin(angle)))
                    return simd_quatf(angle: twist, axis: SIMD3(0, 1, 0)).act(p) * radius
                }
                for segment in 0..<96 {
                    let a = point(Float(segment) / 96 * 2 * .pi), b = point(Float(segment + 1) / 96 * 2 * .pi)
                    let lineColor = SIMD4<Float>(color.x, color.y, color.z, yearIndex == years.count - 1 ? 0.22 : 0.10)
                    wire.append(SphereGPUVertex(position: SIMD4(a, 1), color: lineColor))
                    wire.append(SphereGPUVertex(position: SIMD4(b, 1), color: lineColor))
                }
            }
        }
        points = result; shellCount = shells.count; shellBuffer = buffer(shells)
        lines = buffer(wire); lineCount = wire.count
        refreshPhotoBuffer()
    }
    private func diameter(_ item: MediaSpaceItem) -> Float {
        guard homeSphere else { return 12 }
        return item.kind == "video" ? 13 + min(11, Float(log1p(max(0, item.durationSeconds ?? 0) / 12) * 3.5)) : 10
    }
    func twinkle(_ id: String) {
        guard homeSphere, let point = points.first(where: { $0.item.id == id }), isResident(point) else { return }
        arrival[point.slot] = Float(CACurrentMediaTime() - epoch)
        refreshPhotoBuffer()
    }
    func select(_ id: String?) { guard selectedID != id else { return }; selectedID = id; refreshPhotoBuffer() }
    private func refreshPhotoBuffer() {
        photoInstances = points.map { point in
            let year = Int(point.year) ?? 0
            let hue = Float(year % 5) / 5
            return SphereGPUInstance(position: SIMD4(point.position, 1), color: SIMD4(0.35 + hue * 0.25, 0.79 - hue * 0.18, 0.96, arrival[point.slot] ?? -20),
                                     info: SIMD4(Float(point.slot), uploaded.contains(point.slot) ? 1 : 0, point.item.id == selectedID ? 1 : 0, diameter(point.item)))
        }
        photoBuffer = buffer(photoInstances)
    }
    func isResident(_ point: MediaSpaceSpherePoint) -> Bool { uploaded.contains(point.slot) }
    var residentCount: Int { points.filter { uploaded.contains($0.slot) }.count }
    func upload(_ bytes: Data, for point: MediaSpaceSpherePoint) -> Bool {
        guard slotByKey[point.item.id + "|" + (point.item.thumbnailPath ?? "")] == point.slot, !uploaded.contains(point.slot), bytes.count == Self.textureSize * Self.textureSize * 4,
              let staging = bytes.withUnsafeBytes({ raw in device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared) }),
              let command = queue.makeCommandBuffer(), let encoder = command.makeBlitCommandEncoder() else { return false }
        encoder.copy(from: staging, sourceOffset: 0, sourceBytesPerRow: Self.textureSize * 4,
                     sourceBytesPerImage: bytes.count, sourceSize: MTLSize(width: Self.textureSize, height: Self.textureSize, depth: 1),
                     to: textureArray, destinationSlice: point.slot, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        encoder.endEncoding(); command.commit()
        // Upload and draw share one serial Metal command queue; no CPU wait needed.
        arrival[point.slot] = Float(CACurrentMediaTime() - epoch)
        uploaded.insert(point.slot); refreshPhotoBuffer(); return true
    }
    static func rgba(_ image: CGImage) -> Data? {
        let size = textureSize, count = size * size * 4
        var bytes = Data(count: count)
        let succeeded = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: size, height: size, bitsPerComponent: 8,
                                          bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            let factor = max(CGFloat(size) / CGFloat(image.width), CGFloat(size) / CGFloat(image.height))
            // Keep CGImage row order. The shader maps its top edge to v=0;
            // flipping this bitmap as well would invert every thumbnail.
            context.draw(image, in: CGRect(x: (CGFloat(size) - CGFloat(image.width) * factor) / 2,
                                          y: (CGFloat(size) - CGFloat(image.height) * factor) / 2,
                                          width: CGFloat(image.width) * factor, height: CGFloat(image.height) * factor))
            return true
        }
        return succeeded ? bytes : nil
    }
    func reset() {
        orientation = simd_quatf(angle: -0.18, axis: SIMD3(1, 0, 0)) * simd_quatf(angle: -0.4, axis: SIMD3(0, 1, 0))
        autoAngle = 0
    }
    func freezeRotation() {
        orientation = orientation * simd_quatf(angle: autoAngle, axis: SIMD3(0, 1, 0)); autoAngle = 0
        lastTime = CACurrentMediaTime()
    }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) {
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let command = queue.makeCommandBuffer(), let encoder = command.makeRenderCommandEncoder(descriptor: pass),
              view.bounds.width > 0, view.bounds.height > 0 else { return }
        let now = CACurrentMediaTime()
        if isPlaying { autoAngle += Float(min(0.05, now - lastTime)) * (homeSphere ? 0.043 : 0.075) }
        lastTime = now
        let cameraDistance = Float(3.5 / pow(max(0.55, min(4, zoom)), 0.45))
        let model = simd_float4x4(orientation * simd_quatf(angle: autoAngle, axis: SIMD3(0, 1, 0)))
        var camera = matrix_identity_float4x4; camera.columns.3.z = -cameraDistance
        let projection = Self.perspective(aspect: Float(view.bounds.width / view.bounds.height), near: 0.05, far: 40)
        let selectedPosition = points.first { $0.item.id == selectedID }.map { camera * model * SIMD4($0.position, 1) }
        let focalDepth = selectedPosition.map { -$0.z } ?? (cameraDistance - 0.25)
        var uniforms = SphereGPUUniforms(model: model, view: camera, projection: projection,
                                        viewport: SIMD4(Float(view.bounds.width), Float(view.bounds.height), Float(zoom), autoAngle),
                                        camera: SIMD4(cameraDistance, focalDepth, Float(now - epoch), homeSphere ? (isPlaying ? 2 : 1) : 0))
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<SphereGPUUniforms>.stride, index: 2)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SphereGPUUniforms>.stride, index: 2)
        encoder.setDepthStencilState(depthOff); encoder.setRenderPipelineState(backgroundPipeline)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        encoder.setDepthStencilState(depthRead); encoder.setCullMode(.none)
        if let shellBuffer, let mesh {
            encoder.setRenderPipelineState(shellPipeline); encoder.setVertexBuffer(mesh, offset: 0, index: 0)
            encoder.setVertexBuffer(shellBuffer, offset: 0, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: meshCount, instanceCount: shellCount)
        }
        if let lines {
            encoder.setRenderPipelineState(linePipeline); encoder.setVertexBuffer(lines, offset: 0, index: 0)
            encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: lineCount)
        }
        encoder.setFragmentTexture(textureArray, index: 0)
        if let dust {
            encoder.setRenderPipelineState(dustPipeline); encoder.setVertexBuffer(dust, offset: 0, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: dustCount)
        }
        if let photoBuffer {
            encoder.setDepthStencilState(depthWrite); encoder.setRenderPipelineState(photoPipeline)
            encoder.setVertexBuffer(photoBuffer, offset: 0, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: points.count)
        }
        encoder.endEncoding(); command.present(drawable); command.commit()
        // Use precisely the same model/view/projection and logical point viewport
        // as the vertex shader, including identical billboard size and clip tests.
        hits = points.compactMap { point in
            let eye = camera * model * SIMD4(point.position, 1), clip = projection * eye
            guard clip.w > 0, clip.z >= 0, clip.z <= clip.w else { return nil }
            let ndc = clip / clip.w
            let selected = point.item.id == selectedID
            let size = min(40, max(6, diameter(point.item) * 3.5 / -eye.z)) * (selected ? 1.22 : 1)
            let center = CGPoint(x: CGFloat(ndc.x + 1) * view.bounds.width / 2, y: CGFloat(ndc.y + 1) * view.bounds.height / 2)
            guard CGRect(x: -CGFloat(size), y: -CGFloat(size), width: view.bounds.width + CGFloat(size) * 2,
                         height: view.bounds.height + CGFloat(size) * 2).contains(center) else { return nil }
            return MediaSpaceSphereHit(id: point.item.id, center: center, diameter: CGFloat(size), depth: -eye.z)
        }
        frames += 1; windowFrames += 1
        if now - windowStart >= 1 { measuredFPS = Double(windowFrames) / (now - windowStart); windowStart = now; windowFrames = 0 }
        if !isPlaying || now - lastFrameNotification >= 1 { lastFrameNotification = now; onFrame?() }
    }
    private static func perspective(aspect: Float, near: Float, far: Float) -> simd_float4x4 {
        let y: Float = 1 / tan(44 * .pi / 360), z = far / (near - far)
        return simd_float4x4(columns: (SIMD4(y / aspect, 0, 0, 0), SIMD4(0, y, 0, 0), SIMD4(0, 0, z, -1), SIMD4(0, 0, z * near, 0)))
    }
    private func buildSphereMesh() {
        var vertices: [SIMD4<Float>] = []
        func p(_ longitude: Int, _ latitude: Int) -> SIMD4<Float> {
            let a = Float(longitude) / 32 * 2 * .pi, b = Float(latitude) / 16 * .pi
            return SIMD4(sin(b) * cos(a), cos(b), sin(b) * sin(a), 1)
        }
        for y in 0..<16 { for x in 0..<32 { vertices += [p(x, y), p(x + 1, y), p(x, y + 1), p(x + 1, y), p(x + 1, y + 1), p(x, y + 1)] } }
        mesh = buffer(vertices); meshCount = vertices.count
    }
    private func buildDust() {
        var seed: UInt64 = 81821
        func random() -> Float { seed = seed &* 6364136223846793005 &+ 1; return Float((seed >> 32) % 10000) / 10000 }
        let particles = (0..<340).map { _ -> SphereGPUInstance in
            let point = SIMD4<Float>((random() - 0.5) * 5.8, (random() - 0.5) * 3.4, -1.6 - random() * 3.2, 1)
            let hue = random()
            let color = SIMD4<Float>(0.40 + hue * 0.32, 0.54 + random() * 0.18, 0.68 + (1 - hue) * 0.23, 0.12 + random() * 0.18)
            return SphereGPUInstance(position: point, color: color, info: SIMD4(0, -1, 0, 0.8 + random() * 1.3))
        }
        dust = buffer(particles); dustCount = particles.count
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Uniforms { float4x4 model; float4x4 view; float4x4 projection; float4 viewport; float4 camera; };
    struct Instance { float4 position; float4 color; float4 info; };
    struct Line { float4 position; float4 color; };
    struct Out { float4 position [[position]]; float2 uv; float4 color; float4 data; float3 normal; float3 eye; };
    constant float2 corners[6] = {float2(-1,-1),float2(1,-1),float2(-1,1),float2(1,-1),float2(1,1),float2(-1,1)};
    vertex Out backgroundVertex(uint v [[vertex_id]]) {
        Out o; o.position=float4(corners[v],0.999,1); o.uv=corners[v]; return o;
    }
    fragment float4 backgroundFragment(Out in [[stage_in]], constant Uniforms &u [[buffer(2)]]) {
        float2 p=in.uv*float2(u.viewport.x/u.viewport.y,1);
        float fog=exp(-dot(p,p)*5.5);
        float violet=exp(-dot(p-float2(-.35,.18),p-float2(-.35,.18))*8.);
        float3 color=float3(.018,.026,.045)+fog*float3(.025,.070,.110)+violet*float3(.040,.015,.070);
        if (u.camera.w>.5) {
            // Broad, low-opacity colour washes stay behind the actual media.
            float blue=exp(-dot(p-float2(-.62,.38),p-float2(-.62,.38))*2.1);
            float pink=exp(-dot(p-float2(.75,.16),p-float2(.75,.16))*2.7);
            float green=exp(-dot(p-float2(.35,-.62),p-float2(.35,-.62))*3.2);
            color=float3(.018,.022,.036)+blue*float3(.016,.032,.058)
                +pink*float3(.043,.016,.036)+green*float3(.010,.033,.029);
            float2 pixel=(in.uv*.5+.5)*u.viewport.xy;
            float2 cell=floor(pixel/32.);
            float2 seed=fract(sin(float2(dot(cell,float2(127.1,311.7)),dot(cell,float2(269.5,183.3))))*43758.5453);
            float2 star=(seed*.82+.09)*32.;
            float distance=length(fract(pixel/32.)*32.-star);
            float sparkle=exp(-distance*distance/(.24+seed.x*.65));
            float halo=exp(-distance*distance*.17)*.035;
            float3 tint=mix(float3(.38,.57,.79),float3(.78,.50,.63),seed.y);
            color += tint*(sparkle*.25+halo)*smoothstep(.34,.94,seed.x);
        }
        return float4(color,1);
    }
    vertex Out photoVertex(uint v [[vertex_id]], uint id [[instance_id]], device const Instance *items [[buffer(1)]], constant Uniforms &u [[buffer(2)]]) {
        Instance item=items[id]; Out o;
        float4 eye=u.view*(item.info.y<0 ? item.position : u.model*item.position);
        float4 clip=u.projection*eye;
        float size=item.info.y<0 ? item.info.w : clamp(item.info.w*3.5/-eye.z,6.,40.)*(item.info.z>.5 ? 1.22:1.);
        clip.xy += corners[v]*float2(size/u.viewport.x,size/u.viewport.y)*clip.w;
        o.position=clip; o.uv=corners[v]*float2(.5,-.5)+.5; o.color=item.color;
        o.data=float4(item.info.xyz,-eye.z); return o;
    }
    fragment float4 photoFragment(Out in [[stage_in]], texture2d_array<float> atlas [[texture(0)]], constant Uniforms &u [[buffer(2)]]) {
        float r=length((in.uv-.5)*2.); if(r>1.) discard_fragment();
        if(in.data.y<0) return float4(in.color.rgb,exp(-r*r*4.)*in.color.a);
        constexpr sampler s(filter::linear,address::clamp_to_edge);
        bool selected=in.data.z>.5;
        float amount=selected ? 0. : clamp(abs(in.data.w-u.camera.y)*6.,0.,9.);
        float2 step=float2(amount/128.);
        float3 photo=in.color.rgb*.28;
        if(in.data.y>.5) {
            uint slice=uint(in.data.x);
            photo=atlas.sample(s,in.uv,slice).rgb*.36;
            photo += atlas.sample(s,in.uv+float2(step.x,0),slice).rgb*.12;
            photo += atlas.sample(s,in.uv-float2(step.x,0),slice).rgb*.12;
            photo += atlas.sample(s,in.uv+float2(0,step.y),slice).rgb*.12;
            photo += atlas.sample(s,in.uv-float2(0,step.y),slice).rgb*.12;
            photo += atlas.sample(s,in.uv+step,slice).rgb*.04;
            photo += atlas.sample(s,in.uv-step,slice).rgb*.04;
            photo += atlas.sample(s,in.uv+float2(step.x,-step.y),slice).rgb*.04;
            photo += atlas.sample(s,in.uv+float2(-step.x,step.y),slice).rgb*.04;
        }
        float edge=smoothstep(selected?.82:.91,.99,r);
        float3 accent=selected ? float3(.55,1.,.94) : in.color.rgb*.7;
        photo=mix(photo,accent,edge*(selected?1.:.6));
        if (u.camera.w>1.5) {
            float elapsed=max(0., u.camera.z-in.color.a);
            float arrival=exp(-elapsed*4.)*smoothstep(.40,.94,r);
            photo+=float3(.56,.83,1.)*arrival;
        }
        float dim=selected?1.:clamp(1.-max(0.,in.data.w-u.camera.y)*.15,.58,1.);
        return float4(photo*dim,1.-smoothstep(.97,1.,r));
    }
    vertex Out shellVertex(uint v [[vertex_id]], uint id [[instance_id]], device const float4 *vertices [[buffer(0)]], device const Instance *shells [[buffer(1)]], constant Uniforms &u [[buffer(2)]]) {
        Out o; Instance shell=shells[id]; float3 p=vertices[v].xyz;
        float4 eye=u.view*u.model*float4(p*shell.position.w,1);
        o.position=u.projection*eye; o.data=float4(p,0); o.normal=(u.view*u.model*float4(p,0)).xyz; o.eye=eye.xyz; o.color=shell.color; return o;
    }
    fragment float4 shellFragment(Out in [[stage_in]], constant Uniforms &u [[buffer(2)]]) {
        float rim=pow(1.-abs(dot(normalize(in.normal),normalize(-in.eye))),3.5);
        if (u.camera.w>.5) {
            float light=clamp(dot(normalize(in.normal),normalize(float3(-.6,.6,.25)))*.5+.5,.15,1.);
            float facing=dot(normalize(in.normal),normalize(-in.eye));
            float alpha=.003+rim*(.055+.065*light);
            float3 hue=mix(float3(.20,.32,.46),float3(.46,.67,.78),light);
            return float4(hue,alpha*(facing>0. ? 1. : .24));
        }
        return float4(in.color.rgb,in.color.a*(.08+rim));
    }
    vertex Out lineVertex(uint v [[vertex_id]], device const Line *lines [[buffer(0)]], constant Uniforms &u [[buffer(2)]]) {
        Out o; o.position=u.projection*u.view*u.model*lines[v].position; o.color=lines[v].color; return o;
    }
    fragment float4 lineFragment(Out in [[stage_in]]) { return in.color; }
    """
}
