// Stork Live on Metal: the same computation as `GpuAvatar` in src/gpu.js.
// Per frame the processor does the mesh, the blend weights and the sort (AvatarRig); the graphics chip does the rest in three passes:
//   1. mix the stored offsets into a small half-float texture,
//   2. place, offset, project and blend every Gaussian, back to front, into a half-float picture,
//   3. copy the picture to an 8-bit target, with the mark of a free avatar composited on top.
// `frame(bs:pose:)` draws one picture offscreen and waits for it. A live view uses `drawLive`, which never waits: per-frame data lives in a
// small ring of buffers and the draw order is worked out on a background queue, each frame drawn with the newest order that has arrived.
import Foundation
import Metal
import QuartzCore
import CoreGraphics

// Safe to hand between threads: what several threads touch (slots, draw orders) is guarded by a lock. Drawing calls themselves come from one thread at a time.
public final class AvatarRenderer: @unchecked Sendable {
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

    /// True when the avatar file carries the "Powered by stork.ai" mark (every free library face does). The mark is then always drawn: there is no switch.
    public var hasMark: Bool { watermark != nil }
    /// The mark's lockup in picture pixels from the top left; a tap or click inside it should open `markLink`.
    public var markLinkRect: CGRect? { watermark?.linkRect }
    public static let markLink = Watermark.link
    /// For the parity tools only: draw the mark as it looks this many seconds after it appeared, instead of by the clock.
    @_spi(Testing) public var markTimeOverride: Double? = nil
    /// false: the bird rests on the lockup and does not fly (Reduce Motion). The mark itself is always drawn.
    public var markAnimated = true
    /// The band across the top of the picture (Session.swift: no site key in a release build, or a key that belongs to another site); 0 when there is none.
    /// A tap or click on it should open the key's page.
    public var noticeHeight: Int { notice == nil ? 0 : NoticeBand.height }
    private var notice: NoticeBand? = nil
    private var noticeLayer: MTLTexture? = nil       // the band's own layer, for an avatar file without a mark

    let rig: AvatarRig
    private let queue: MTLCommandQueue
    private let library: MTLLibrary
    private let pOff: MTLRenderPipelineState, pDraw: MTLRenderPipelineState, pCopy: MTLRenderPipelineState
    private let pCopyBand: MTLRenderPipelineState?   // for an avatar file without a mark, when the band is on
    private var pPresent: [UInt: MTLRenderPipelineState] = [:]
    private let statBuf: MTLBuffer, readBuf: MTLBuffer
    private let tB: MTLTexture, tOff: MTLTexture, tImg: MTLTexture, tOut: MTLTexture
    private let oH: Int
    private var frameIndex = 0

    // What the processor writes for one frame. A frame in flight on the graphics chip keeps its slot until it is drawn.
    private final class Slot {
        let tri: MTLBuffer, ck: MTLBuffer, uni: MTLBuffer
        let wm: MTLTexture?
        var wmState: Watermark.State? = nil
        var busy = false
        init(tri: MTLBuffer, ck: MTLBuffer, uni: MTLBuffer, wm: MTLTexture?) { self.tri = tri; self.ck = ck; self.uni = uni; self.wm = wm }
    }
    // A draw order. The sorter writes into one that no frame is using, then it becomes the current one.
    private final class Order {
        let buf: MTLBuffer
        var uses = 0, seq = -1
        init(_ b: MTLBuffer) { buf = b }
    }
    private var slots: [Slot] = []
    private var orders: [Order] = []
    private var current: Order? = nil
    private var sortBusy = false
    private var lastSortMs = 0.0
    private let lock = NSLock()
    private let sortQueue = DispatchQueue(label: "ai.stork.live.order", qos: .userInteractive)
    private let watermark: Watermark?
    private let markStart = CACurrentMediaTime()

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

        // ---- the mark of a free avatar, and per-frame data in a ring of three: 8 x vec4 per triangle (uTri), the blend weights (uCk), the uniforms, the mark's picture
        watermark = try Watermark(pack: A, size: rig.SIZE)
        guard let rb = dev.makeBuffer(length: rig.SIZE * rig.SIZE * 4, options: .storageModeShared) else { throw RenderError.metal("no memory for the frame buffers") }
        readBuf = rb
        for _ in 0..<3 {
            guard let tbuf = dev.makeBuffer(length: max(rig.NT, 1) * 32 * 4, options: .storageModeShared), let cb = dev.makeBuffer(length: 96 * 16, options: .storageModeShared),
                  let ub = dev.makeBuffer(length: MemoryLayout<FrameUniforms>.stride, options: .storageModeShared)
            else { throw RenderError.metal("no memory for the frame buffers") }
            memset(tbuf.contents(), 0, tbuf.length)
            var wt: MTLTexture? = nil
            if watermark != nil {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: rig.SIZE, height: rig.SIZE, mipmapped: false)
                d.usage = .shaderRead; d.storageMode = AvatarRenderer.uploadStorage(dev)
                guard let t = dev.makeTexture(descriptor: d) else { throw RenderError.metal("no memory for the mark") }
                wt = t
            }
            slots.append(Slot(tri: tbuf, ck: cb, uni: ub, wm: wt))
        }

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
        pCopy = try pipeline("vs_full", watermark != nil ? "fs_copy_mark" : "fs_copy", .rgba8Unorm, blend: false)
        pCopyBand = watermark != nil ? nil : try pipeline("vs_full", "fs_copy_mark", .rgba8Unorm, blend: false)
        library = lib
    }

    /// Shows the band across the top of the picture with this line of text, or takes it away (nil). Call it on the thread that draws.
    /// It is drawn on the mark's layer; an avatar file without a mark gets that layer just for this, as `setNotice` in src/gpu.js does.
    @_spi(Testing) public func setNotice(_ text: String?, link: String = "stork.ai/live") {
        let band = text.map { NoticeBand(text: $0, link: link) }
        guard band != notice else { return }
        notice = band
        if let wm = watermark {
            wm.notice = band
            for s in slots { s.wmState = nil }               // every slot's copy of the layer is drawn again, with the band on it
        } else if let band = band {
            // a new texture each time, so a frame still on its way to the screen keeps the one it was drawn with
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: size, height: size, mipmapped: false)
            d.usage = .shaderRead; d.storageMode = AvatarRenderer.uploadStorage(device)
            let n = size
            if let t = device.makeTexture(descriptor: d) {
                band.layer(size: n) { bytes, rowBytes in t.replace(region: MTLRegionMake2D(0, 0, n, n), mipmapLevel: 0, withBytes: bytes, bytesPerRow: rowBytes) }
                noticeLayer = t
            }
        } else { noticeLayer = nil }
    }

    /// Draws one frame into the renderer's own 8-bit picture and waits until it is drawn.
    /// `bs`: the controls (mouth numbers, then eye numbers). `pose`: 7 head-pose numbers (3 rotation, 3 translation, 1 scale), zeros for the canonical pose.
    public func frame(bs: [Float], pose: [Float]) throws {
        let t0 = DispatchTime.now().uptimeNanoseconds
        guard let slot = takeSlot() else { throw RenderError.metal("frames are still being drawn; do not mix frame() with a live view") }
        let seq = frameIndex; frameIndex += 1
        prepare(slot, bs, pose)
        if seq % max(1, options.sortEvery) == 0 || current == nil {
            let input = rig.sortInput(td: UnsafePointer(slot.tri.contents().bindMemory(to: Float.self, capacity: rig.NT * 32)))
            try sortQueue.sync { try self.sortNow(input, seq) }
        }
        let order = holdOrder()!
        let t1 = DispatchTime.now().uptimeNanoseconds
        guard let cmd = queue.makeCommandBuffer() else { release(slot, order); throw RenderError.metal("no command buffer") }
        do { try encode(cmd, slot, order) } catch { release(slot, order); throw error }
        // ---- bring the picture back for readRGBA()
        guard let bl = cmd.makeBlitCommandEncoder() else { release(slot, order); throw RenderError.metal("no encoder") }
        bl.copy(from: tOut, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: size, height: size, depth: 1),
                to: readBuf, destinationOffset: 0, destinationBytesPerRow: size * 4, destinationBytesPerImage: size * size * 4)
        bl.endEncoding()
        cmd.commit(); cmd.waitUntilCompleted()
        release(slot, order)
        if let e = cmd.error { throw RenderError.metal("frame failed: \(e)") }
        let t2 = DispatchTime.now().uptimeNanoseconds
        lastTimings = Timings(cpu: Double(t1 - t0) / 1e6, gpu: Double(t2 - t1) / 1e6)
    }

    // MARK: live drawing (StorkLiveView)

    struct LiveReport {
        var cpuMs = 0.0        // on the calling thread: mesh, blend weights, the mark, encoding
        var gpuMs = 0.0        // the graphics chip's own time for this frame
        var frameMs = 0.0      // from the start of the call until the frame was drawn
        var sortMs = 0.0       // the newest background sort
        var orderLag = 0       // how many frames old the draw order was
        var failed = false
    }

    /// Draws one frame to `target` (a drawable's texture) and returns at once; `done` is called on another thread when the frame has been drawn.
    /// Returns false, having drawn nothing, when three frames are already waiting for the graphics chip.
    func drawLive(bs: [Float], pose: [Float], target: MTLTexture, present: MTLDrawable?, snapshot: ((CGImage?) -> Void)?, done: @escaping (LiveReport) -> Void) -> Bool {
        let t0 = CACurrentMediaTime()
        guard let slot = takeSlot() else { return false }
        let seq = frameIndex; frameIndex += 1
        prepare(slot, bs, pose)
        let input = rig.sortInput(td: UnsafePointer(slot.tri.contents().bindMemory(to: Float.self, capacity: rig.NT * 32)))
        if current == nil {                      // the first frame waits for its order, so no picture is ever drawn unsorted
            do { try sortQueue.sync { try self.sortNow(input, seq) } } catch { release(slot, nil); return false }
        } else {
            lock.lock(); let start = !sortBusy; if start { sortBusy = true }; lock.unlock()
            if start { sortQueue.async { try? self.sortNow(input, seq); self.lock.lock(); self.sortBusy = false; self.lock.unlock() } }
        }
        let order = holdOrder()!
        var report = LiveReport(); report.orderLag = seq - order.seq
        lock.lock(); report.sortMs = lastSortMs; lock.unlock()
        guard let cmd = queue.makeCommandBuffer(), (try? encode(cmd, slot, order)) != nil else { release(slot, order); return false }
        var shot: MTLBuffer? = nil
        if snapshot != nil, let b = device.makeBuffer(length: size * size * 4, options: .storageModeShared), let bl = cmd.makeBlitCommandEncoder() {
            bl.copy(from: tOut, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: size, height: size, depth: 1),
                    to: b, destinationOffset: 0, destinationBytesPerRow: size * 4, destinationBytesPerImage: size * size * 4)
            bl.endEncoding(); shot = b
        }
        // ---- the finished picture, scaled to fit the view (a centred square), as a browser scales the canvas element
        let dp = MTLRenderPassDescriptor(); dp.colorAttachments[0].texture = target; dp.colorAttachments[0].loadAction = .clear; dp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1); dp.colorAttachments[0].storeAction = .store
        guard let pp = presentPipeline(target.pixelFormat), let ep = cmd.makeRenderCommandEncoder(descriptor: dp) else { release(slot, order); return false }
        let side = Double(min(target.width, target.height))
        ep.setViewport(MTLViewport(originX: (Double(target.width) - side) / 2, originY: (Double(target.height) - side) / 2, width: side, height: side, znear: 0, zfar: 1))
        ep.setRenderPipelineState(pp); ep.setFragmentTexture(tOut, index: 0); ep.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); ep.endEncoding()
        if let d = present { cmd.present(d) }
        let n = size
        cmd.addCompletedHandler { [weak self] cb in
            self?.release(slot, order)
            report.gpuMs = max(0, cb.gpuEndTime - cb.gpuStartTime) * 1000; report.frameMs = (CACurrentMediaTime() - t0) * 1000; report.failed = cb.error != nil
            if let snapshot = snapshot { snapshot(shot.flatMap { AvatarRenderer.image(Data(bytes: $0.contents(), count: n * n * 4), n) }) }
            done(report)
        }
        report.cpuMs = (CACurrentMediaTime() - t0) * 1000
        cmd.commit()
        return true
    }

    // MARK: one frame's work

    private func takeSlot() -> Slot? {
        lock.lock(); defer { lock.unlock() }
        guard let s = slots.first(where: { !$0.busy }) else { return nil }
        s.busy = true; return s
    }
    private func holdOrder() -> Order? {
        lock.lock(); defer { lock.unlock() }
        current?.uses += 1; return current
    }
    private func release(_ slot: Slot, _ order: Order?) {
        lock.lock(); slot.busy = false; if let o = order { o.uses -= 1 }; lock.unlock()
    }

    /// Runs on the sort queue: works out the order for `input` in a buffer no frame is using, then makes it the current one.
    private func sortNow(_ input: AvatarRig.SortInput, _ seq: Int) throws {
        let t0 = CACurrentMediaTime()
        lock.lock()
        var o = orders.first(where: { $0.uses == 0 && $0 !== current })
        lock.unlock()
        if o == nil {
            guard let b = device.makeBuffer(length: rig.N * 4, options: .storageModeShared) else { throw RenderError.metal("no memory for the draw order") }
            o = Order(b)
            lock.lock(); orders.append(o!); lock.unlock()
        }
        rig.sort(input, into: o!.buf.contents().bindMemory(to: UInt32.self, capacity: rig.N))
        lock.lock(); o!.seq = seq; current = o; lastSortMs = (CACurrentMediaTime() - t0) * 1000; lock.unlock()
    }

    /// The processor's share: mesh, blend weights, uniforms and (when it has changed) the mark's picture, written into the frame's slot.
    private func prepare(_ slot: Slot, _ bs: [Float], _ pose: [Float]) {
        rig.update(bs: bs, pose: pose, exactZ: options.exactZ, td: slot.tri.contents().bindMemory(to: Float.self, capacity: rig.NT * 32))
        rig.ck.withUnsafeBytes { slot.ck.contents().copyMemory(from: $0.baseAddress!, byteCount: 96 * 16) }
        let R = rig.R
        var u = FrameUniforms()
        u.r0 = SIMD4(R[0], R[3], R[6], 0); u.r1 = SIMD4(R[1], R[4], R[7], 0); u.r2 = SIMD4(R[2], R[5], R[8], 0)   // gpu.js uploads R row-major with transpose = true
        u.tw = SIMD4(Float(rig.twx), Float(rig.twy), Float(rig.twz), 0)
        u.size = Float(rig.SIZE); u.c = Float(rig.C); u.d = Float(rig.D); u.s = Float(rig.sc)
        slot.uni.contents().copyMemory(from: &u, byteCount: MemoryLayout<FrameUniforms>.stride)
        if let wm = watermark, let tex = slot.wm {
            let t = markTimeOverride ?? (markAnimated ? CACurrentMediaTime() - markStart : 10), state = Watermark.state(t)
            if state == .fly || slot.wmState != state || markTimeOverride != nil {   // redrawn only while the bird flies or when the state changes
                let n = size
                wm.draw(t) { bytes, rowBytes in tex.replace(region: MTLRegionMake2D(0, 0, n, n), mipmapLevel: 0, withBytes: bytes, bytesPerRow: rowBytes) }
                slot.wmState = state
            }
        }
    }

    /// Passes 1 to 3: the finished 8-bit picture in `tOut`.
    private func encode(_ cmd: MTLCommandBuffer, _ slot: Slot, _ order: Order) throws {
        // ---- pass 1: mix the offsets
        let d1 = MTLRenderPassDescriptor(); d1.colorAttachments[0].texture = tOff; d1.colorAttachments[0].loadAction = .dontCare; d1.colorAttachments[0].storeAction = .store
        guard let e1 = cmd.makeRenderCommandEncoder(descriptor: d1) else { throw RenderError.metal("no encoder") }
        e1.setRenderPipelineState(pOff); e1.setFragmentTexture(tB, index: 0); e1.setFragmentBuffer(slot.ck, offset: 0, index: 0)
        e1.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); e1.endEncoding()
        // ---- pass 2: place, offset, project and blend every Gaussian
        let d2 = MTLRenderPassDescriptor(); d2.colorAttachments[0].texture = tImg; d2.colorAttachments[0].loadAction = .clear; d2.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0); d2.colorAttachments[0].storeAction = .store
        guard let e2 = cmd.makeRenderCommandEncoder(descriptor: d2) else { throw RenderError.metal("no encoder") }
        e2.setRenderPipelineState(pDraw); e2.setCullMode(.none)
        e2.setVertexBuffer(order.buf, offset: 0, index: 0); e2.setVertexBuffer(statBuf, offset: 0, index: 1); e2.setVertexBuffer(slot.tri, offset: 0, index: 2); e2.setVertexBuffer(slot.uni, offset: 0, index: 3)
        e2.setVertexTexture(tOff, index: 0)
        e2.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: rig.N); e2.endEncoding()
        // ---- pass 3: copy to the 8-bit picture, the mark on top
        let d3 = MTLRenderPassDescriptor(); d3.colorAttachments[0].texture = tOut; d3.colorAttachments[0].loadAction = .dontCare; d3.colorAttachments[0].storeAction = .store
        guard let e3 = cmd.makeRenderCommandEncoder(descriptor: d3) else { throw RenderError.metal("no encoder") }
        e3.setFragmentTexture(tImg, index: 0)
        if let w = slot.wm { e3.setRenderPipelineState(pCopy); e3.setFragmentTexture(w, index: 1) }
        else if let w = noticeLayer, let p = pCopyBand { e3.setRenderPipelineState(p); e3.setFragmentTexture(w, index: 1) }
        else { e3.setRenderPipelineState(pCopy) }
        e3.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); e3.endEncoding()
    }

    private func presentPipeline(_ format: MTLPixelFormat) -> MTLRenderPipelineState? {
        if let p = pPresent[format.rawValue] { return p }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "vs_present"); d.fragmentFunction = library.makeFunction(name: "fs_present"); d.colorAttachments[0].pixelFormat = format
        guard let p = try? device.makeRenderPipelineState(descriptor: d) else { return nil }
        pPresent[format.rawValue] = p; return p
    }

    /// The last frame as 8-bit RGBA, top row first, `size * size * 4` bytes. Alpha is 255 everywhere, as on the web canvas.
    public func readRGBA() -> [UInt8] {
        let n = size * size * 4
        return [UInt8](UnsafeBufferPointer(start: readBuf.contents().bindMemory(to: UInt8.self, capacity: n), count: n))
    }

    /// The last frame as an image. The numbers are written as they are, tagged sRGB: the same bytes a browser canvas holds.
    public func makeCGImage() -> CGImage? { AvatarRenderer.image(Data(readRGBA()), size) }

    static func image(_ rgba: Data, _ size: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: rgba as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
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
