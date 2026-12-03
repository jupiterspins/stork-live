// Stork Live on Metal: the same computation as `GpuAvatar` in src/gpu.js.
// Per frame the processor does the mesh, the blend weights and the sort (AvatarRig); the graphics chip does the rest in three passes:
//   1. mix the stored offsets into a small half-float texture,
//   2. place, offset, project and blend every Gaussian, back to front, into a half-float picture,
//   3. copy the picture to an 8-bit target.
import Foundation
import Metal
import CoreGraphics

public final class AvatarRenderer {
    public struct Options {
        /// Add each moving Gaussian's depth offset before sorting (the web client runs with this on).
        public var exactZ = true
        /// Re-sort every n-th frame (1 = every frame).
        public var sortEvery = 1
        public init() {}
    }

    public enum RenderError: Error, CustomStringConvertible {
        case noDevice
        case unsupported(String)
        case metal(String)
        public var description: String {
            switch self {
            case .noDevice: return "no Metal device"
            case .unsupported(let m): return m
            case .metal(let m): return "Metal: \(m)"
            }
        }
    }

    /// Milliseconds spent on the last frame.
    public struct Timings {
        public var cpu = 0.0       // mesh + blend weights + depth + sort
        public var gpu = 0.0       // encode, submit, wait until drawn
        public var total: Double { cpu + gpu }
    }

    public let device: MTLDevice
    /// Width and height of the picture in pixels (512 for every avatar so far).
    public let size: Int
    /// Number of Gaussians.
    public let count: Int
    /// Controls per frame: `mouthControls` mouth numbers followed by `eyeControls` eye numbers.
    public let mouthControls: Int
    public let eyeControls: Int
    public var controls: Int { mouthControls + eyeControls }
    public let framesPerSecond: Double
    public var options: Options
    public private(set) var lastTimings = Timings()

    private let rig: AvatarRig
    private let queue: MTLCommandQueue
    private let pOff: MTLRenderPipelineState, pDraw: MTLRenderPipelineState, pCopy: MTLRenderPipelineState
    private let statBuf: MTLBuffer, triBuf: MTLBuffer, orderBuf: MTLBuffer, ckBuf: MTLBuffer, uniBuf: MTLBuffer, readBuf: MTLBuffer
    private let tB: MTLTexture, tOff: MTLTexture, tImg: MTLTexture, tOut: MTLTexture
    private let oH: Int
    private var frameIndex = 0

    private struct FrameUniforms {
        var r0 = SIMD4<Float>(repeating: 0), r1 = SIMD4<Float>(repeating: 0), r2 = SIMD4<Float>(repeating: 0)
        var tw = SIMD4<Float>(repeating: 0)
        var size: Float = 0, c: Float = 0, d: Float = 0, s: Float = 0
    }

    public init(pack A: AvatarPack, device: MTLDevice? = nil, options: Options = Options()) throws {
        guard let dev = device ?? MTLCreateSystemDefaultDevice() else { throw RenderError.noDevice }
        self.device = dev; self.options = options
        let rig = try AvatarRig(pack: A); self.rig = rig
        size = rig.SIZE; count = rig.N; mouthControls = rig.KM; eyeControls = rig.KE; framesPerSecond = rig.fps
        let N = rig.N, NF = rig.NF, K = rig.K, NA = rig.NA
        guard K == 24 else { throw RenderError.unsupported("shader is written for 24 blend sets") }
        guard let q = dev.makeCommandQueue() else { throw RenderError.metal("no command queue") }
        queue = q

        // ---- static per-Gaussian data: 5 x vec4 each (uStat)
        let bary = try A.floats("bary"), tid = try A.int32s("tid"), fOff = try A.floats("f_off"), fOp = try A.floats("f_op"), fQ = try A.floats("f_q"), fLs = try A.floats("f_ls"), fCol = try A.floats("f_col")
        let rPos = try A.floats("r_pos"), rW = try A.floats("r_w"), rOp = try A.floats("r_op"), rQ = try A.floats("r_q"), rLs = try A.floats("r_ls"), rCol = try A.floats("r_col")
        let act = try A.int32s("act"), Bq = try A.int8s("Bq")
        guard fOp.count >= NF, fQ.count >= NF * 4, fLs.count >= NF * 3, fCol.count >= NF * 3, rOp.count >= rig.NR, rQ.count >= rig.NR * 4, rLs.count >= rig.NR * 3, rCol.count >= rig.NR * 3, Bq.count >= NA * K * 14
        else { throw AvatarPack.LoadError.badManifest("array sizes do not agree with each other") }
        var actOf = [Int32](repeating: -1, count: N); for a in 0..<NA { actOf[Int(act[a])] = Int32(a) }
        guard let sb = dev.makeBuffer(length: N * 20 * 4, options: .storageModeShared) else { throw RenderError.metal("no memory for the Gaussians") }
        statBuf = sb
        let sd = sb.contents().bindMemory(to: Float.self, capacity: N * 20)
        memset(sb.contents(), 0, N * 20 * 4)
        for i in 0..<N {
            let b = i * 20, face = i < NF, j = i - NF
            if face {
                sd[b] = bary[i * 3]; sd[b + 1] = bary[i * 3 + 1]; sd[b + 2] = bary[i * 3 + 2]; sd[b + 3] = Float(tid[i])
                sd[b + 4] = fOff[i * 3]; sd[b + 5] = fOff[i * 3 + 1]; sd[b + 6] = fOff[i * 3 + 2]; sd[b + 7] = fOp[i]
                for d in 0..<4 { sd[b + 8 + d] = fQ[i * 4 + d] }
                for d in 0..<3 { sd[b + 12 + d] = fLs[i * 3 + d]; sd[b + 16 + d] = fCol[i * 3 + d] }
            } else {
                sd[b] = rPos[j * 3]; sd[b + 1] = rPos[j * 3 + 1]; sd[b + 2] = rPos[j * 3 + 2]; sd[b + 3] = rW[j]; sd[b + 7] = rOp[j]
                for d in 0..<4 { sd[b + 8 + d] = rQ[j * 4 + d] }
                for d in 0..<3 { sd[b + 12 + d] = rLs[j * 3 + d]; sd[b + 16 + d] = rCol[j * 3 + d] }
            }
            sd[b + 15] = Float(actOf[i] + 1); sd[b + 19] = face ? 0 : 1
        }

        // ---- the stored offsets (uB): one layer per blend set, 4 texels (16 slots, 14 used) per moving Gaussian, signed bytes
        let oH = max(1, Int((Double(NA * 4) / 1024).rounded(.up))); self.oH = oH
        let bd = MTLTextureDescriptor(); bd.textureType = .type2DArray; bd.pixelFormat = .rgba8Snorm; bd.width = 1024; bd.height = oH; bd.arrayLength = K; bd.usage = .shaderRead
        bd.storageMode = AvatarRenderer.uploadStorage(dev)
        guard let tb = dev.makeTexture(descriptor: bd) else { throw RenderError.metal("no memory for the offsets") }
        tB = tb
        var layer = [Int8](repeating: 0, count: 1024 * oH * 4)
        for k in 0..<K {
            layer.withUnsafeMutableBufferPointer { dst in
                Bq.withUnsafeBufferPointer { src in
                    for n in 0..<NA { let s = (n * K + k) * 14, d = n * 16; for c in 0..<14 { dst[d + c] = src[s + c] } }
                }
                tb.replace(region: MTLRegionMake2D(0, 0, 1024, oH), mipmapLevel: 0, slice: k, withBytes: dst.baseAddress!, bytesPerRow: 1024 * 4, bytesPerImage: 1024 * oH * 4)
            }
        }

        // ---- render targets: mixed offsets (half float), the picture (half float so thin layers do not band), the 8-bit result
        func target(_ w: Int, _ h: Int, _ f: MTLPixelFormat) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: w, height: h, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]; d.storageMode = .private
            guard let t = dev.makeTexture(descriptor: d) else { throw RenderError.metal("no memory for a render target") }
            return t
        }
        tOff = try target(1024, oH, .rgba16Float); tImg = try target(rig.SIZE, rig.SIZE, .rgba16Float); tOut = try target(rig.SIZE, rig.SIZE, .rgba8Unorm)

        // ---- per-frame data: 8 x vec4 per triangle (uTri), the draw order, the blend weights (uCk), the uniforms
        guard let tbuf = dev.makeBuffer(length: max(rig.NT, 1) * 32 * 4, options: .storageModeShared), let ob = dev.makeBuffer(length: N * 4, options: .storageModeShared),
              let cb = dev.makeBuffer(length: 96 * 16, options: .storageModeShared), let ub = dev.makeBuffer(length: MemoryLayout<FrameUniforms>.stride, options: .storageModeShared),
              let rb = dev.makeBuffer(length: rig.SIZE * rig.SIZE * 4, options: .storageModeShared)
        else { throw RenderError.metal("no memory for the frame buffers") }
        triBuf = tbuf; orderBuf = ob; ckBuf = cb; uniBuf = ub; readBuf = rb
        memset(tbuf.contents(), 0, tbuf.length)
        let ord = ob.contents().bindMemory(to: UInt32.self, capacity: N); for i in 0..<N { ord[i] = UInt32(i) }

        // ---- programs
        let lib: MTLLibrary
        do { lib = try dev.makeLibrary(source: storkLiveShaderSource, options: nil) } catch { throw RenderError.metal("shaders did not compile: \(error)") }
        func pipeline(_ vs: String, _ fs: String, _ format: MTLPixelFormat, blend: Bool) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: vs); d.fragmentFunction = lib.makeFunction(name: fs)
            let c = d.colorAttachments[0]!; c.pixelFormat = format
            if blend {   // gl.blendFunc(ONE, ONE_MINUS_SRC_ALPHA): colours arrive already multiplied by their alpha
                c.isBlendingEnabled = true; c.rgbBlendOperation = .add; c.alphaBlendOperation = .add
                c.sourceRGBBlendFactor = .one; c.sourceAlphaBlendFactor = .one; c.destinationRGBBlendFactor = .oneMinusSourceAlpha; c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            do { return try dev.makeRenderPipelineState(descriptor: d) } catch { throw RenderError.metal("pipeline \(vs)/\(fs): \(error)") }
        }
        pOff = try pipeline("vs_full", "fs_off", .rgba16Float, blend: false)
        pDraw = try pipeline("vs_splat", "fs_splat", .rgba16Float, blend: true)
        pCopy = try pipeline("vs_full", "fs_copy", .rgba8Unorm, blend: false)
    }

    /// Draws one frame into the renderer's own 8-bit picture and waits until it is drawn.
    /// `bs`: the controls (mouth numbers, then eye numbers). `pose`: 7 head-pose numbers (3 rotation, 3 translation, 1 scale), zeros for the canonical pose.
    public func frame(bs: [Float], pose: [Float]) throws {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let sort = frameIndex % max(1, options.sortEvery) == 0
        frameIndex += 1
        rig.update(bs: bs, pose: pose, exactZ: options.exactZ, sort: sort,
                   td: triBuf.contents().bindMemory(to: Float.self, capacity: rig.NT * 32), order: orderBuf.contents().bindMemory(to: UInt32.self, capacity: rig.N))
        rig.ck.withUnsafeBytes { ckBuf.contents().copyMemory(from: $0.baseAddress!, byteCount: 96 * 16) }
        let R = rig.R
        var u = FrameUniforms()
        u.r0 = SIMD4(R[0], R[3], R[6], 0); u.r1 = SIMD4(R[1], R[4], R[7], 0); u.r2 = SIMD4(R[2], R[5], R[8], 0)   // gpu.js uploads R row-major with transpose = true
        u.tw = SIMD4(Float(rig.twx), Float(rig.twy), Float(rig.twz), 0)
        u.size = Float(rig.SIZE); u.c = Float(rig.C); u.d = Float(rig.D); u.s = Float(rig.sc)
        uniBuf.contents().copyMemory(from: &u, byteCount: MemoryLayout<FrameUniforms>.stride)
        let t1 = DispatchTime.now().uptimeNanoseconds

        guard let cmd = queue.makeCommandBuffer() else { throw RenderError.metal("no command buffer") }
        // ---- pass 1: mix the offsets
        let d1 = MTLRenderPassDescriptor(); d1.colorAttachments[0].texture = tOff; d1.colorAttachments[0].loadAction = .dontCare; d1.colorAttachments[0].storeAction = .store
        guard let e1 = cmd.makeRenderCommandEncoder(descriptor: d1) else { throw RenderError.metal("no encoder") }
        e1.setRenderPipelineState(pOff); e1.setFragmentTexture(tB, index: 0); e1.setFragmentBuffer(ckBuf, offset: 0, index: 0)
        e1.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); e1.endEncoding()
        // ---- pass 2: place, offset, project and blend every Gaussian
        let d2 = MTLRenderPassDescriptor(); d2.colorAttachments[0].texture = tImg; d2.colorAttachments[0].loadAction = .clear; d2.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0); d2.colorAttachments[0].storeAction = .store
        guard let e2 = cmd.makeRenderCommandEncoder(descriptor: d2) else { throw RenderError.metal("no encoder") }
        e2.setRenderPipelineState(pDraw); e2.setCullMode(.none)
        e2.setVertexBuffer(orderBuf, offset: 0, index: 0); e2.setVertexBuffer(statBuf, offset: 0, index: 1); e2.setVertexBuffer(triBuf, offset: 0, index: 2); e2.setVertexBuffer(uniBuf, offset: 0, index: 3)
        e2.setVertexTexture(tOff, index: 0)
        e2.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: rig.N); e2.endEncoding()
        // ---- pass 3: copy to the 8-bit picture
        let d3 = MTLRenderPassDescriptor(); d3.colorAttachments[0].texture = tOut; d3.colorAttachments[0].loadAction = .dontCare; d3.colorAttachments[0].storeAction = .store
        guard let e3 = cmd.makeRenderCommandEncoder(descriptor: d3) else { throw RenderError.metal("no encoder") }
        e3.setRenderPipelineState(pCopy); e3.setFragmentTexture(tImg, index: 0)
        e3.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); e3.endEncoding()
        // ---- bring the picture back for readRGBA()
        guard let bl = cmd.makeBlitCommandEncoder() else { throw RenderError.metal("no encoder") }
        bl.copy(from: tOut, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: size, height: size, depth: 1),
                to: readBuf, destinationOffset: 0, destinationBytesPerRow: size * 4, destinationBytesPerImage: size * size * 4)
        bl.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
        if let e = cmd.error { throw RenderError.metal("frame failed: \(e)") }
        let t2 = DispatchTime.now().uptimeNanoseconds
        lastTimings = Timings(cpu: Double(t1 - t0) / 1e6, gpu: Double(t2 - t1) / 1e6)
    }

    /// The last frame as 8-bit RGBA, top row first, `size * size * 4` bytes. Alpha is 255 everywhere, as on the web canvas.
    public func readRGBA() -> [UInt8] {
        let n = size * size * 4
        return [UInt8](UnsafeBufferPointer(start: readBuf.contents().bindMemory(to: UInt8.self, capacity: n), count: n))
    }

    /// The last frame as an image. The numbers are written as they are, tagged sRGB: the same bytes a browser canvas holds.
    public func makeCGImage() -> CGImage? {
        let data = Data(readRGBA()) as CFData
        guard let provider = CGDataProvider(data: data), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    private static func uploadStorage(_ dev: MTLDevice) -> MTLStorageMode {
        #if os(macOS)
        return dev.hasUnifiedMemory ? .shared : .managed
        #else
        return .shared
        #endif
    }
}
