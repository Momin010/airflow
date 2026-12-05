import Foundation
import Metal
import MetalKit
import ImageIO
import UniformTypeIdentifiers
import simd
import FoamKit

// MARK: - GPU-matching structs
// Laid out as loose Floats so Swift's stride matches MSL's packed_float3 exactly.

struct SurfVert {
    var px: Float, py: Float, pz: Float
    var nx: Float, ny: Float, nz: Float
    var val: Float
}

struct LineVert {
    var px: Float, py: Float, pz: Float
    var tx: Float, ty: Float, tz: Float
    var speed: Float
    var arc: Float
    var side: Float
}

struct Uniforms {
    var viewProj = matrix_identity_float4x4
    var model = matrix_identity_float4x4
    var normalMat = matrix_identity_float4x4
    var cameraPos = SIMD4<Float>(0, 0, 0, 1)
    var lightDir = SIMD4<Float>(-0.4, -0.75, -0.5, 0)
    var params = SIMD4<Float>(0, 1, 0, 0)     // valMin, valMax, time, lineWidth
    var params2 = SIMD4<Float>(0, 0, 1, 1)    // animate, surfaceMode, exposure, lineOpacity
    var params3 = SIMD4<Float>(0, 1, 0, 1)    // bloom, aspect, fresnel, animSpeed
}

// MARK: - camera

struct OrbitCamera {
    var target = SIMD3<Float>(0, 0, 0)
    var distance: Float = 1.2
    /// Near-side-on: the body lies along screen X with the nose to the left,
    /// which is the classic wind-tunnel framing.
    var azimuth: Float = 0.42
    var elevation: Float = 0.20
    var fov: Float = 40 * .pi / 180

    var position: SIMD3<Float> {
        let ce = cos(elevation), se = sin(elevation)
        return target + SIMD3<Float>(distance * ce * sin(azimuth),
                                     distance * se,
                                     distance * ce * cos(azimuth))
    }

    func viewMatrix() -> float4x4 {
        look(from: position, at: target, up: SIMD3<Float>(0, 1, 0))
    }

    func projMatrix(aspect: Float) -> float4x4 {
        perspective(fov: fov, aspect: aspect, near: max(distance * 0.002, 1e-4), far: distance * 40)
    }
}

func look(from eye: SIMD3<Float>, at c: SIMD3<Float>, up: SIMD3<Float>) -> float4x4 {
    let f = simd_normalize(c - eye)
    var upv = up
    if abs(simd_dot(f, upv)) > 0.999 { upv = SIMD3<Float>(0, 0, 1) }
    let s = simd_normalize(simd_cross(f, upv))
    let u = simd_cross(s, f)
    return float4x4(columns: (
        SIMD4<Float>(s.x, u.x, -f.x, 0),
        SIMD4<Float>(s.y, u.y, -f.y, 0),
        SIMD4<Float>(s.z, u.z, -f.z, 0),
        SIMD4<Float>(-simd_dot(s, eye), -simd_dot(u, eye), simd_dot(f, eye), 1)))
}

func perspective(fov: Float, aspect: Float, near: Float, far: Float) -> float4x4 {
    let y = 1 / tan(fov * 0.5)
    let x = y / aspect
    let z = far / (near - far)
    return float4x4(columns: (
        SIMD4<Float>(x, 0, 0, 0),
        SIMD4<Float>(0, y, 0, 0),
        SIMD4<Float>(0, 0, z, -1),
        SIMD4<Float>(0, 0, z * near, 0)))
}

/// Rotate so the flow axis lies along screen X and model +Y stays up.
func orientation(longAxis: Int) -> float4x4 {
    switch longAxis {
    case 2:  // +Z (nose) -> -X, so the wake trails to the right
        return float4x4(columns: (
            SIMD4<Float>(0, 0, 1, 0),
            SIMD4<Float>(0, 1, 0, 0),
            SIMD4<Float>(-1, 0, 0, 0),
            SIMD4<Float>(0, 0, 0, 1)))
    case 1:  // +Y -> -X
        return float4x4(columns: (
            SIMD4<Float>(0, 1, 0, 0),
            SIMD4<Float>(-1, 0, 0, 0),
            SIMD4<Float>(0, 0, 1, 0),
            SIMD4<Float>(0, 0, 0, 1)))
    default:
        return matrix_identity_float4x4
    }
}

// MARK: - renderable payload

struct SceneData {
    var surfVerts: [SurfVert] = []
    var surfIndices: [UInt32] = []
    var lineVerts: [LineVert] = []
    var lineIndices: [UInt32] = []
    var surfRange: SIMD2<Float> = SIMD2(0, 1)
    var speedRange: SIMD2<Float> = SIMD2(0, 1)
    var centre = SIMD3<Float>(0, 0, 0)
    var radius: Float = 1
    var longAxis: Int = 2
}

// MARK: - renderer

final class Renderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    let queue: MTLCommandQueue

    private var bgPSO: MTLRenderPipelineState!
    private var surfPSO: MTLRenderPipelineState!
    private var linePSO: MTLRenderPipelineState!
    private var brightPSO: MTLRenderPipelineState!
    private var blurPSO: MTLRenderPipelineState!
    private var compPSO: MTLRenderPipelineState!
    private var depthState: MTLDepthStencilState!
    private var depthStateNoWrite: MTLDepthStencilState!

    private var sceneTex: MTLTexture!
    private var depthTex: MTLTexture!
    private var brightTex: MTLTexture!
    private var blurTex: MTLTexture!
    private var texSize = CGSize.zero

    private var surfVB: MTLBuffer?
    private var surfIB: MTLBuffer?
    private var lineVB: MTLBuffer?
    private var lineIB: MTLBuffer?
    private var lutSurf: MTLBuffer?
    private var lutLine: MTLBuffer?
    private var surfIndexCount = 0
    private var lineIndexCount = 0

    // live settings, written from SwiftUI
    var camera = OrbitCamera()
    var showSurface = true
    var showLines = true
    var animate = true
    var animSpeed: Float = 0.6
    var lineWidth: Float = 0.0009
    var lineOpacity: Float = 1.0
    var exposure: Float = 1.15
    var bloom: Float = 0.55
    var fresnel: Float = 0.35
    var surfaceNeutral = false
    var surfRange = SIMD2<Float>(0, 1)
    var speedRange = SIMD2<Float>(0, 60)
    var modelMatrix = matrix_identity_float4x4

    private var startTime = CFAbsoluteTimeGetCurrent()

    /// Set AIRFLOW_SNAPSHOT=<path> to have the app write one rendered frame to
    /// disk once data is loaded. Used to verify the render without screenshotting
    /// the whole desktop.
    private var snapshotPath: String? = ProcessInfo.processInfo.environment["AIRFLOW_SNAPSHOT"]
    private var readyFrames = 0

    init?(device: MTLDevice) {
        guard let q = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = q
        super.init()
        do { try buildPipelines() } catch {
            NSLog("Airflow: pipeline build failed — \(error)")
            return nil
        }
        setSurfaceColormap(.coolWarm)
        setLineColormap(.turbo)
    }

    private func buildPipelines() throws {
        let lib = try device.makeLibrary(source: shaderSource, options: nil)
        let hdr = MTLPixelFormat.rgba16Float

        func make(_ v: String, _ f: String, _ fmt: MTLPixelFormat,
                  blend: Bool = false, depth: Bool = false) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: v)
            d.fragmentFunction = lib.makeFunction(name: f)
            d.colorAttachments[0].pixelFormat = fmt
            if blend {
                d.colorAttachments[0].isBlendingEnabled = true
                d.colorAttachments[0].rgbBlendOperation = .add
                d.colorAttachments[0].alphaBlendOperation = .add
                d.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
                d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                d.colorAttachments[0].sourceAlphaBlendFactor = .one
                d.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            if depth { d.depthAttachmentPixelFormat = .depth32Float }
            return try device.makeRenderPipelineState(descriptor: d)
        }

        bgPSO    = try make("bgVS", "bgFS", hdr, depth: true)
        surfPSO  = try make("surfVS", "surfFS", hdr, depth: true)
        linePSO  = try make("lineVS", "lineFS", hdr, blend: true, depth: true)
        brightPSO = try make("bgVS", "brightFS", hdr)
        blurPSO   = try make("bgVS", "blurFS", hdr)
        compPSO   = try make("bgVS", "compositeFS", .bgra8Unorm)

        let dd = MTLDepthStencilDescriptor()
        dd.depthCompareFunction = .less
        dd.isDepthWriteEnabled = true
        depthState = device.makeDepthStencilState(descriptor: dd)
        dd.isDepthWriteEnabled = false
        depthStateNoWrite = device.makeDepthStencilState(descriptor: dd)
    }

    private func makeLUT(_ m: Colormap) -> MTLBuffer? {
        let lut = m.lut()
        return device.makeBuffer(bytes: lut,
                                 length: MemoryLayout<SIMD4<Float>>.stride * lut.count,
                                 options: .storageModeManaged)
    }

    func setSurfaceColormap(_ m: Colormap) { lutSurf = makeLUT(m) }
    func setLineColormap(_ m: Colormap)    { lutLine = makeLUT(m) }

    private func buf<T>(_ a: [T]) -> MTLBuffer? {
        guard !a.isEmpty else { return nil }
        return device.makeBuffer(bytes: a, length: MemoryLayout<T>.stride * a.count,
                                 options: .storageModeManaged)
    }

    func uploadSurface(verts: [SurfVert], indices: [UInt32]) {
        surfVB = buf(verts)
        surfIB = buf(indices)
        surfIndexCount = indices.count
    }

    func uploadLines(verts: [LineVert], indices: [UInt32]) {
        lineVB = buf(verts)
        lineIB = buf(indices)
        lineIndexCount = indices.count
    }

    // MARK: - offscreen targets

    private func ensureTargets(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        if size == texSize, sceneTex != nil { return }
        texSize = size
        let w = Int(size.width), h = Int(size.height)

        func tex(_ fmt: MTLPixelFormat, _ tw: Int, _ th: Int, _ usage: MTLTextureUsage) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: max(tw,1),
                                                             height: max(th,1), mipmapped: false)
            d.usage = usage
            d.storageMode = .private
            return device.makeTexture(descriptor: d)
        }
        sceneTex  = tex(.rgba16Float, w, h, [.renderTarget, .shaderRead])
        depthTex  = tex(.depth32Float, w, h, [.renderTarget])
        brightTex = tex(.rgba16Float, w/2, h/2, [.renderTarget, .shaderRead])
        blurTex   = tex(.rgba16Float, w/2, h/2, [.renderTarget, .shaderRead])
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        ensureTargets(size)
    }

    // MARK: - draw

    func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let lutS = lutSurf, let lutL = lutLine else { return }
        let size = view.drawableSize
        ensureTargets(size)
        guard let sceneTex, let depthTex, let brightTex, let blurTex else { return }
        guard let cb = queue.makeCommandBuffer() else { return }

        let aspect = Float(max(size.width, 1) / max(size.height, 1))
        var U = Uniforms()
        U.viewProj = camera.projMatrix(aspect: aspect) * camera.viewMatrix()
        U.model = modelMatrix
        U.normalMat = modelMatrix       // rotation only, so inverse-transpose == itself
        let cp = camera.position
        U.cameraPos = SIMD4<Float>(cp.x, cp.y, cp.z, 1)
        U.params = SIMD4<Float>(surfRange.x, surfRange.y,
                                Float(CFAbsoluteTimeGetCurrent() - startTime), lineWidth)
        U.params2 = SIMD4<Float>(animate ? 1 : 0, surfaceNeutral ? 1 : 0, exposure, lineOpacity)
        U.params3 = SIMD4<Float>(bloom, aspect, fresnel, animSpeed)

        // ---- scene pass ----
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = sceneTex
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].storeAction = .store
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        rp.depthAttachment.texture = depthTex
        rp.depthAttachment.loadAction = .clear
        rp.depthAttachment.clearDepth = 1
        rp.depthAttachment.storeAction = .dontCare

        if let e = cb.makeRenderCommandEncoder(descriptor: rp) {
            e.setRenderPipelineState(bgPSO)
            e.setDepthStencilState(depthStateNoWrite)
            e.setFragmentBytes(&U, length: MemoryLayout<Uniforms>.stride, index: 1)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

            e.setDepthStencilState(depthState)

            if showSurface, let vb = surfVB, let ib = surfIB, surfIndexCount > 0 {
                e.setRenderPipelineState(surfPSO)
                e.setVertexBuffer(vb, offset: 0, index: 0)
                e.setVertexBytes(&U, length: MemoryLayout<Uniforms>.stride, index: 1)
                e.setFragmentBytes(&U, length: MemoryLayout<Uniforms>.stride, index: 1)
                e.setFragmentBuffer(lutS, offset: 0, index: 2)
                e.drawIndexedPrimitives(type: .triangle, indexCount: surfIndexCount,
                                        indexType: .uint32, indexBuffer: ib, indexBufferOffset: 0)
            }
            if showLines, let vb = lineVB, let ib = lineIB, lineIndexCount > 0 {
                var LU = U
                LU.params.x = speedRange.x
                LU.params.y = speedRange.y
                e.setRenderPipelineState(linePSO)
                e.setVertexBuffer(vb, offset: 0, index: 0)
                e.setVertexBytes(&LU, length: MemoryLayout<Uniforms>.stride, index: 1)
                e.setVertexBuffer(lutL, offset: 0, index: 2)
                e.setFragmentBytes(&LU, length: MemoryLayout<Uniforms>.stride, index: 1)
                e.drawIndexedPrimitives(type: .triangle, indexCount: lineIndexCount,
                                        indexType: .uint32, indexBuffer: ib, indexBufferOffset: 0)
            }
            e.endEncoding()
        }

        // ---- bloom ----
        func fullscreen(_ target: MTLTexture, _ pso: MTLRenderPipelineState,
                        _ setup: (MTLRenderCommandEncoder) -> Void) {
            let d = MTLRenderPassDescriptor()
            d.colorAttachments[0].texture = target
            d.colorAttachments[0].loadAction = .clear
            d.colorAttachments[0].storeAction = .store
            d.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            guard let e = cb.makeRenderCommandEncoder(descriptor: d) else { return }
            e.setRenderPipelineState(pso)
            setup(e)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            e.endEncoding()
        }

        if bloom > 0.001 {
            fullscreen(brightTex, brightPSO) { e in
                e.setFragmentTexture(sceneTex, index: 0)
                e.setFragmentBytes(&U, length: MemoryLayout<Uniforms>.stride, index: 1)
            }
            let tw = Float(brightTex.width), th = Float(brightTex.height)
            var h = SIMD2<Float>(1.4 / tw, 0), v = SIMD2<Float>(0, 1.4 / th)
            fullscreen(blurTex, blurPSO) { e in
                e.setFragmentTexture(brightTex, index: 0)
                e.setFragmentBytes(&h, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
            }
            fullscreen(brightTex, blurPSO) { e in
                e.setFragmentTexture(blurTex, index: 0)
                e.setFragmentBytes(&v, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
            }
        }

        // ---- composite to screen ----
        let fd = MTLRenderPassDescriptor()
        fd.colorAttachments[0].texture = drawable.texture
        fd.colorAttachments[0].loadAction = .clear
        fd.colorAttachments[0].storeAction = .store
        fd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        if let e = cb.makeRenderCommandEncoder(descriptor: fd) {
            e.setRenderPipelineState(compPSO)
            e.setFragmentTexture(sceneTex, index: 0)
            e.setFragmentTexture(bloom > 0.001 ? brightTex : blurTex, index: 1)
            e.setFragmentBytes(&U, length: MemoryLayout<Uniforms>.stride, index: 1)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            e.endEncoding()
        }

        // ---- optional offscreen snapshot ----
        var shot: MTLTexture?
        if let path = snapshotPath, surfIndexCount > 0, lineIndexCount > 0 {
            readyFrames += 1
            if readyFrames > 45 {
                let d = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm, width: Int(size.width),
                    height: Int(size.height), mipmapped: false)
                d.usage = [.renderTarget, .shaderRead]
                d.storageMode = .managed
                if let t = device.makeTexture(descriptor: d) {
                    let sd = MTLRenderPassDescriptor()
                    sd.colorAttachments[0].texture = t
                    sd.colorAttachments[0].loadAction = .clear
                    sd.colorAttachments[0].storeAction = .store
                    if let e = cb.makeRenderCommandEncoder(descriptor: sd) {
                        e.setRenderPipelineState(compPSO)
                        e.setFragmentTexture(sceneTex, index: 0)
                        e.setFragmentTexture(bloom > 0.001 ? brightTex : blurTex, index: 1)
                        e.setFragmentBytes(&U, length: MemoryLayout<Uniforms>.stride, index: 1)
                        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                        e.endEncoding()
                    }
                    if let blit = cb.makeBlitCommandEncoder() {
                        blit.synchronize(resource: t); blit.endEncoding()
                    }
                    shot = t
                    snapshotPath = nil
                    cb.addCompletedHandler { _ in Renderer.writePNG(t, to: path) }
                }
            }
        }
        _ = shot

        cb.present(drawable)
        cb.commit()
    }

    /// Write a BGRA texture out as a PNG.
    static func writePNG(_ tex: MTLTexture, to path: String) {
        let w = tex.width, h = tex.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        bytes.withUnsafeMutableBytes { buf in
            tex.getBytes(buf.baseAddress!, bytesPerRow: w * 4,
                         from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        // BGRA -> RGBA
        for i in stride(from: 0, to: bytes.count, by: 4) {
            bytes.swapAt(i, i + 2)
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                                bytesPerRow: w * 4, space: cs,
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: false,
                                intent: .defaultIntent)
        else { return }
        let url = URL(fileURLWithPath: path) as CFURL
        guard let dst = CGImageDestinationCreateWithURL(url, "public.png" as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(dst, img, nil)
        CGImageDestinationFinalize(dst)
        FileHandle.standardError.write("Airflow: snapshot -> \(path)\n".data(using: .utf8)!)
    }
}
