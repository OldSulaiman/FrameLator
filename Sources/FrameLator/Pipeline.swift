import Foundation
import Metal
import MetalFX
import CoreVideo
import CoreMedia
import VideoToolbox
import QuartzCore
import ImageIO
import CoreGraphics

let FW = 1920, FH = 1080
// VideoToolbox low-latency interpolation on M1 accepts at most 921,600 px per frame,
// so 1080p is split into 3 overlapping 1920x480 strips (180 px overlap, seams blended).
let stripH = 480
let stripOffsets = [0, 300, 600]

func makePixelBuffer(_ attrs: [String: Any], _ w: Int, _ h: Int, fallback: OSType) -> CVPixelBuffer? {
    var fmt = fallback
    if let f = attrs[kCVPixelBufferPixelFormatTypeKey as String] as? NSNumber { fmt = f.uint32Value }
    if let arr = attrs[kCVPixelBufferPixelFormatTypeKey as String] as? [NSNumber], let f = arr.first { fmt = f.uint32Value }
    var a = attrs
    a[kCVPixelBufferPixelFormatTypeKey as String] = fmt
    a[kCVPixelBufferWidthKey as String] = w
    a[kCVPixelBufferHeightKey as String] = h
    a[kCVPixelBufferIOSurfacePropertiesKey as String] = [:] as [String: Any]
    a[kCVPixelBufferMetalCompatibilityKey as String] = true
    var pb: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, w, h, fmt, a as CFDictionary, &pb) == kCVReturnSuccess else { return nil }
    return pb
}

// ---------------------------------------------------------------- textures

final class TexPool {
    let device: MTLDevice
    let desc: MTLTextureDescriptor
    private var free: [MTLTexture] = []
    private let lock = NSLock()
    init(device: MTLDevice) {
        self.device = device
        desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: FW, height: FH, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        desc.storageMode = .private
    }
    func take() -> RGBTex {
        lock.lock(); let t = free.popLast(); lock.unlock()
        return RGBTex(tex: t ?? device.makeTexture(descriptor: desc)!, pool: self)
    }
    fileprivate func give(_ t: MTLTexture) { lock.lock(); free.append(t); lock.unlock() }
}

final class RGBTex {
    let tex: MTLTexture
    private let pool: TexPool
    init(tex: MTLTexture, pool: TexPool) { self.tex = tex; self.pool = pool }
    deinit { pool.give(tex) }
}

struct NV12Tex {
    let y: MTLTexture, uv: MTLTexture
    let refs: [CVMetalTexture]
    let fullRange: Bool
    init?(_ pb: CVPixelBuffer, cache: CVMetalTextureCache) {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        var ry: CVMetalTexture?, ruv: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .r8Unorm, w, h, 0, &ry) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .rg8Unorm, w / 2, h / 2, 1, &ruv) == kCVReturnSuccess,
              let ry, let ruv, let ty = CVMetalTextureGetTexture(ry), let tuv = CVMetalTextureGetTexture(ruv)
        else { return nil }
        y = ty; uv = tuv; refs = [ry, ruv]
        fullRange = CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    }
}

/// One unique game frame (owned copy, reused from a ring).
final class Slot {
    let nv12: CVPixelBuffer
    let tex: NV12Tex
    let pyr: [MTLTexture]          // luma 960x540, 480x270, 240x135, 120x68
    let strips: [CVPixelBuffer]    // VideoToolbox inputs (may be empty)
    var pts: Double = 0
    var index: Int64 = 0
    var rgb: RGBTex?

    init?(device: MTLDevice, cache: CVMetalTextureCache, stripAttrs: [String: Any]?) {
        guard let pb = makePixelBuffer([:], FW, FH, fallback: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
              let t = NV12Tex(pb, cache: cache) else { return nil }
        nv12 = pb; tex = t
        var p: [MTLTexture] = []
        var w = FW / 2, h = FH / 2
        for _ in 0..<4 {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: w, height: h, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]; d.storageMode = .private
            p.append(device.makeTexture(descriptor: d)!)
            w /= 2; h = (h + 1) / 2
        }
        pyr = p
        if let stripAttrs {
            strips = (0..<3).compactMap { _ in makePixelBuffer(stripAttrs, FW, stripH, fallback: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) }
        } else { strips = [] }
    }
}

private func copyNV12(from src: CVPixelBuffer, to dst: CVPixelBuffer, srcRow0: Int, rows: Int) {
    CVPixelBufferLockBaseAddress(src, .readOnly); CVPixelBufferLockBaseAddress(dst, [])
    defer { CVPixelBufferUnlockBaseAddress(src, .readOnly); CVPixelBufferUnlockBaseAddress(dst, []) }
    for plane in 0..<2 {
        guard let s = CVPixelBufferGetBaseAddressOfPlane(src, plane), let d = CVPixelBufferGetBaseAddressOfPlane(dst, plane) else { continue }
        let sb = CVPixelBufferGetBytesPerRowOfPlane(src, plane), db = CVPixelBufferGetBytesPerRowOfPlane(dst, plane)
        let r0 = plane == 0 ? srcRow0 : srcRow0 / 2
        let n = min(plane == 0 ? rows : rows / 2, CVPixelBufferGetHeightOfPlane(dst, plane))
        let bytes = min(sb, db, CVPixelBufferGetWidthOfPlane(dst, plane) * (plane == 0 ? 1 : 2))
        if sb == db && r0 == 0 {
            memcpy(d, s, db * n)
        } else {
            for r in 0..<n { memcpy(d + r * db, s + (r0 + r) * sb, bytes) }
        }
    }
}

// ---------------------------------------------------------------- display queue

final class DisplayQueue {
    struct Item { let tex: RGBTex; let generated: Bool; var cap: Double = 0 }   // cap = capture time this image represents
    private var items: [Item] = []
    private let lock = NSLock()
    private(set) var current: Item?
    // latency control: show frames in order, one per refresh, but keep
    // (screen time - capture time) at the lowest value that never runs dry
    var marginMs: Double = 0              // user safety margin
    private var readyLats: [Double] = []  // how late frames become ready (ms after capture)
    private(set) var targetMs: Double = 80
    private var errAvg: Double = 0
    private var cooldownUntil = 0.0
    private var lastPush = 0.0
    private(set) var underflows = 0, driftDrops = 0, holds = 0
    private var events: [String] = []
    var target: Int { Int((targetMs / 16.7).rounded()) }   // for stats only

    var onPush: (([Item]) -> Void)?     // direct-present mode: bypass the queue

    func push(_ frames: [Item]) {
        if let direct = onPush { direct(frames); return }
        lock.lock(); defer { lock.unlock() }
        let now = CACurrentMediaTime()
        lastPush = now
        if let f = frames.first {
            readyLats.append((now - f.cap) * 1000)
            if readyLats.count > 120 { readyLats.removeFirst() }
            // worst recent readiness + one refresh of phase + margin
            let worst = readyLats.sorted()[Int(Double(readyLats.count - 1) * 0.97)]
            targetMs = worst + 16.7 + 3 + marginMs
        }
        items.append(contentsOf: frames)
        if items.count > 16 { let n = items.count - 8; items.removeFirst(n); driftDrops += n; events.append("OVERFLOW drop \(n)") }
    }

    /// Called once per display refresh.
    func pick(at time: Double) -> (Item?, Bool) {
        lock.lock(); defer { lock.unlock() }
        guard let front = items.first else {
            if current != nil && time - lastPush < 0.06 { underflows += 1; events.append("UNDERFLOW") }
            return (current, false)
        }
        // control on "now" (when we pick), not on the future presentation time
        let lat = (CACurrentMediaTime() - front.cap) * 1000
        errAvg = errAvg * 0.9 + (lat - targetMs) * 0.1
        if time > cooldownUntil {
            if errAvg > 10 && items.count >= 2 {
                // too far behind: skip one frame (a generated one if possible)
                let idx = items.prefix(2).firstIndex { $0.generated } ?? 0
                items.remove(at: idx); driftDrops += 1
                errAvg -= 16.7; cooldownUntil = time + 0.25
                events.append(String(format: "catch-up drop (lat %.0f > %.0f)", lat, targetMs))
            }
        }
        guard !items.isEmpty else { return (current, false) }
        current = items.removeFirst()
        return (current, true)
    }
    func drainLog() -> [String] { lock.lock(); defer { lock.unlock() }; let l = events; events = []; return l }
}

// ---------------------------------------------------------------- pipeline

final class Pipeline {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let settings: Settings
    let stats: Stats
    let display = DisplayQueue()
    let pool: TexPool
    private var cache: CVMetalTextureCache!
    private var ps: [String: MTLComputePipelineState] = [:]
    private(set) var library: MTLLibrary!

    private var slots: [Slot] = []
    private var slotIdx = 0
    private var frameCounter: Int64 = 0
    private var prev: Slot?
    private var pprev: Slot?
    private let work = DispatchQueue(label: "work", qos: .userInteractive)
    private let pendLock = NSLock()
    private var pending = 0

    // flow
    private var flowTex: [String: MTLTexture] = [:]
    private var edgeHist: [MTLTexture] = []
    private var edgeIdx = 0
    // VideoToolbox
    private var vtProcs: [VTFrameProcessor] = []
    private var vtDst: [CVPixelBuffer] = []
    private var vtDstTex: [NV12Tex] = []
    private(set) var vtAvailable = false
    // MetalFX
    private var mfx: MTLFXFrameInterpolator?
    private var mfxDepth: MTLTexture?
    private var mfxMotion: MTLTexture?
    private var mfxTried = false
    private(set) var mfxAvailable = false
    // the latest real frame, for the translator
    private let lastLock = NSLock()
    private var lastReal: RGBTex?
    private var rgba8: MTLTexture?

    /// The newest real game frame as RGBA8 bytes (1920x1080), or nil before the first frame.
    func latestRGBA() -> (data: Data, w: Int, h: Int)? {
        lastLock.lock(); let src = lastReal; lastLock.unlock()
        guard let src else { return nil }
        if rgba8 == nil {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: FW, height: FH, mipmapped: false)
            d.usage = [.shaderWrite, .shaderRead]; d.storageMode = .shared
            rgba8 = device.makeTexture(descriptor: d)
        }
        guard let dst = rgba8, let cb = queue.makeCommandBuffer(), let e = cb.makeComputeCommandEncoder() else { return nil }
        e.setTexture(src.tex, index: 0); e.setTexture(dst, index: 1)
        run(e, "toRGBA8", FW, FH); e.endEncoding()
        cb.commit(); cb.waitUntilCompleted()
        var data = Data(count: FW * FH * 4)
        data.withUnsafeMutableBytes { p in
            dst.getBytes(p.baseAddress!, bytesPerRow: FW * 4, from: MTLRegionMake2D(0, 0, FW, FH), mipmapLevel: 0)
        }
        return (data, FW, FH)
    }

    // "4K look"
    private var spatial: MTLFXSpatialScaler?
    private var big4K: MTLTexture?
    private var spatialTried = false
    // dedup
    private var lastSample: [UInt8] = []
    private var dedupLogged = 0
    private var lastUniqueT: Double = 0
    private var uniqueIntervals: [Double] = []

    init(settings: Settings, stats: Stats) throws {
        self.settings = settings; self.stats = stats
        device = MTLCreateSystemDefaultDevice()!
        queue = device.makeCommandQueue()!
        pool = TexPool(device: device)
        var c: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &c)
        cache = c!
        library = try device.makeLibrary(source: shaderSource, options: nil)
        for n in ["down2", "toRGB", "flowLevel", "median3", "stripComposite", "flowToMotion", "finalize", "staticEdges", "fxaa", "downFrom4K", "toRGBA8"] {
            ps[n] = try device.makeComputePipelineState(function: library.makeFunction(name: n)!)
        }
        // flow grids (level px cell = 4): L3 60x34, L2 120x68, L1 240x135
        func ft(_ n: String, _ w: Int, _ h: Int) {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]; d.storageMode = .private
            flowTex[n] = device.makeTexture(descriptor: d)!
        }
        for _ in 0..<2 {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: FW, height: FH, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]; d.storageMode = .private
            edgeHist.append(device.makeTexture(descriptor: d)!)
        }
        ft("L4", 30, 17); ft("L4m", 30, 17)
        ft("L3", 60, 34); ft("L3m", 60, 34)
        ft("L2", 120, 68); ft("L2m", 120, 68)
        ft("L1", 240, 135); ft("L1m", 240, 135); ft("L1r", 240, 135)

        // VideoToolbox low latency (3 strips)
        var stripAttrs: [String: Any]? = nil
        if VTLowLatencyFrameInterpolationConfiguration.isSupported {
            for _ in 0..<3 {
                guard let cfg = VTLowLatencyFrameInterpolationConfiguration(frameWidth: FW, frameHeight: stripH, numberOfInterpolatedFrames: 1) else { break }
                let p = VTFrameProcessor()
                do { try p.startSession(configuration: cfg) } catch { log("VT start error \(error)"); break }
                vtProcs.append(p)
                stripAttrs = cfg.sourcePixelBufferAttributes
                if let d = makePixelBuffer(cfg.destinationPixelBufferAttributes, FW, stripH, fallback: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
                   let t = NV12Tex(d, cache: cache) {
                    vtDst.append(d); vtDstTex.append(t)
                    log("VT dst fmt \(String(format: "%08x", CVPixelBufferGetPixelFormatType(d))) full=\(t.fullRange)")
                }
            }
            vtAvailable = vtProcs.count == 3 && vtDst.count == 3
        }
        if !vtAvailable { stripAttrs = nil; vtProcs.forEach { $0.endSession() }; vtProcs = [] }
        log("VT available: \(vtAvailable)")

        for _ in 0..<4 {
            guard let s = Slot(device: device, cache: cache, stripAttrs: stripAttrs) else { throw NSError(domain: "FrameLator", code: 1) }
            slots.append(s)
        }
    }

    // ------------------------------------------------ capture side

    func ingest(_ pb: CVPixelBuffer, pts: Double) {
        stats.with { $0.captured += 1 }
        guard CVPixelBufferGetWidth(pb) == FW, CVPixelBufferGetHeight(pb) == FH else {
            stats.with { $0.signal = "\(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) (need 1920x1080)" }
            return
        }
        // duplicates are skipped, but never leave the screen without a fresh frame for > 100 ms
        // (menus, pause, loading screens, the very first frame)
        if isDuplicate(pb) && lastUniqueT > 0 && pts - lastUniqueT < 0.1 { stats.with { $0.dups += 1 }; return }

        pendLock.lock()
        if pending >= 2 { pendLock.unlock(); stats.with { $0.dropped += 1 }; return }
        pending += 1
        pendLock.unlock()

        let slot = slots[slotIdx % slots.count]; slotIdx += 1
        copyNV12(from: pb, to: slot.nv12, srcRow0: 0, rows: FH)
        for (k, s) in slot.strips.enumerated() { copyNV12(from: slot.nv12, to: s, srcRow0: stripOffsets[k], rows: stripH) }
        slot.pts = pts
        slot.index = frameCounter; frameCounter += 1

        if lastUniqueT > 0 {
            let iv = pts - lastUniqueT
            if iv > 0.040 || iv < 0.027 { log(String(format: "unique interval %.1fms", iv * 1000)) }
            uniqueIntervals.append(pts - lastUniqueT)
            if uniqueIntervals.count > 30 { uniqueIntervals.removeFirst() }
            let avg = uniqueIntervals.reduce(0, +) / Double(uniqueIntervals.count)
            stats.with { $0.signal = String(format: "1080p, game ≈ %.0f fps", 1 / max(avg, 0.001)) }
        }
        lastUniqueT = pts
        stats.with { $0.unique += 1 }
        work.async { self.process(slot) }
    }

    /// The capture card adds per-pixel noise, so frames are never bit-identical.
    /// Compare 16x16-pixel block means instead: noise averages out, real changes don't.
    private var lastBlocks: [Float] = []
    private var lumaCheck = 0
    private var dupHistory: [Bool] = []
    private func isDuplicate(_ pb: CVPixelBuffer) -> Bool {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) else { return false }
        let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let bw = FW / 16, bh = FH / 16          // 120 x 67 blocks
        var blocks = [Float](repeating: 0, count: bw * bh)
        for by in 0..<bh {
            for sy in 0..<4 {
                let row = base + (by * 16 + sy * 4 + 1) * bpr
                for bx in 0..<bw {
                    let p = row + bx * 16 + 1
                    blocks[by * bw + bx] += Float(Int(p[0]) + Int(p[4]) + Int(p[8]) + Int(p[12]))
                }
            }
        }
        for i in 0..<blocks.count { blocks[i] *= 1.0 / 16.0 }
        lumaCheck += 1
        if lumaCheck % 120 == 0 {
            var hist = [Int](repeating: 0, count: 256); var n = 0
            var yy = 0
            while yy < FH { let row = base + yy * bpr; var x = 0; while x < FW { hist[Int(row[x])] += 1; n += 1; x += 3 }; yy += 3 }
            func pct(_ q: Double) -> Int { var acc = 0; for v in 0..<256 { acc += hist[v]; if Double(acc) >= q * Double(n) { return v } }; return 255 }
            let below16 = hist[0..<16].reduce(0, +), above235 = hist[236...].reduce(0, +)
            let p01 = pct(0.001)
            stats.with { $0.raisedBlackCount = p01 >= 26 ? $0.raisedBlackCount + 1 : 0 }
            log("luma p0.1=\(pct(0.001)) p1=\(pct(0.01)) p50=\(pct(0.5)) p99=\(pct(0.99)) p99.9=\(pct(0.999)) <16:\(below16) >235:\(above235) of \(n)")
        }
        defer { lastBlocks = blocks }
        guard lastBlocks.count == blocks.count else { return false }
        var changed = 0; var changed2 = 0; var maxD: Float = 0; var sum: Float = 0; var signed: Float = 0
        for i in 0..<blocks.count {
            signed += blocks[i] - lastBlocks[i]
            let d = abs(blocks[i] - lastBlocks[i])
            sum += d; maxD = max(maxD, d)
            if d > 4.0 { changed += 1 }
            if d > 1.5 { changed2 += 1 }
        }
        // noise averages to ~0; a fade / lighting change shifts every block the same way
        let shift = abs(signed / Float(blocks.count))
        let dup = changed < 6 && shift < 0.15
        if dedupLogged < 400 {
            dedupLogged += 1
            log(String(format: "dedup changed=%d c2=%d max=%.2f mean=%.3f shift=%.3f dup=%d", changed, changed2, maxD, sum / Float(blocks.count), shift, dup ? 1 : 0))
        }
        return dup
    }

    // ------------------------------------------------ debug dump (touch ~/Library/Logs/FrameLator/dump)

    private let dumpFlag = debugDir.appendingPathComponent("dump")
    private func dump(_ set: [(String, MTLTexture)]) {
        let dir = dumpFlag.deletingLastPathComponent().appendingPathComponent("dumps")
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, t) in set { savePNG(t, dir.appendingPathComponent("\(name).png"), maskToo: name.contains("gen") && !name.contains("noprotect")) }
        log("dumped \(set.count) frames")
    }

    private func savePNG(_ t: MTLTexture, _ url: URL, maskToo: Bool) {
        let bpr = FW * 8
        guard let buf = device.makeBuffer(length: bpr * FH, options: .storageModeShared), let cb = queue.makeCommandBuffer(),
              let bl = cb.makeBlitCommandEncoder() else { return }
        bl.copy(from: t, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: FW, height: FH, depth: 1),
                to: buf, destinationOffset: 0, destinationBytesPerRow: bpr, destinationBytesPerImage: bpr * FH)
        bl.endEncoding(); cb.commit(); cb.waitUntilCompleted()
        let src = buf.contents().assumingMemoryBound(to: Float16.self)
        var rgb = [UInt8](repeating: 255, count: FW * FH * 4)
        var mask = [UInt8](repeating: 255, count: FW * FH * 4)
        for i in 0..<(FW * FH) {
            for c in 0..<3 { rgb[i * 4 + c] = UInt8(max(0, min(255, Float(src[i * 4 + c]) * 255 + 0.5))) }
            let a = Float(src[i * 4 + 3])
            let g = UInt8(rgb[i * 4 + 1] / 2)
            mask[i * 4] = a > 0.75 ? 255 : g; mask[i * 4 + 1] = (a > 0.25 && a <= 0.75) ? 255 : g; mask[i * 4 + 2] = g
        }
        func write(_ px: [UInt8], _ u: URL) {
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            guard let ctx = CGContext(data: UnsafeMutableRawPointer(mutating: px), width: FW, height: FH, bitsPerComponent: 8, bytesPerRow: FW * 4,
                                      space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let img = ctx.makeImage(),
                  let dst = CGImageDestinationCreateWithURL(u as CFURL, "public.png" as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dst, img, nil); CGImageDestinationFinalize(dst)
        }
        write(rgb, url)
        if maskToo { write(mask, url.deletingPathExtension().appendingPathExtension("mask.png")) }
    }

    // ------------------------------------------------ GPU helpers

    private func run(_ enc: MTLComputeCommandEncoder, _ name: String, _ w: Int, _ h: Int) {
        let p = ps[name]!
        enc.setComputePipelineState(p)
        let tw = p.threadExecutionWidth, th = max(1, p.maxTotalThreadsPerThreadgroup / tw)
        enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: tw, height: min(th, 8), depth: 1))
    }

    private func encodePrep(_ cb: MTLCommandBuffer, _ s: Slot) {
        let e = cb.makeComputeCommandEncoder()!
        e.setTexture(s.tex.y, index: 0); e.setTexture(s.tex.uv, index: 1); e.setTexture(s.rgb!.tex, index: 2)
        run(e, "toRGB", FW, FH)
        var src: MTLTexture = s.tex.y
        for t in s.pyr {
            e.setTexture(src, index: 0); e.setTexture(t, index: 1)
            run(e, "down2", t.width, t.height)
            src = t
        }
        e.endEncoding()
    }

    struct FlowP { var cell: Float; var radius: Int32; var step: Float; var useParent: Int32; var pdiv: Int32; var pscale: Float; var zeroBias: Float; var lambda: Float }

    private func encodeFlow(_ cb: MTLCommandBuffer, _ a: Slot, _ b: Slot) {
        let e = cb.makeComputeCommandEncoder()!
        func level(_ lv: Int, _ outName: String, _ parent: MTLTexture?, _ p: FlowP) {
            var p = p
            e.setTexture(a.pyr[lv], index: 0); e.setTexture(b.pyr[lv], index: 1)
            e.setTexture(parent ?? flowTex["L4m"]!, index: 2)
            let o = flowTex[outName]!
            e.setTexture(o, index: 3)
            e.setBytes(&p, length: MemoryLayout<FlowP>.stride, index: 0)
            run(e, "flowLevel", o.width, o.height)
        }
        func median(_ src: String, _ dst: String) {
            e.setTexture(flowTex[src]!, index: 0); e.setTexture(flowTex[dst]!, index: 1)
            run(e, "median3", flowTex[dst]!.width, flowTex[dst]!.height)
        }
        // L4 (120x68): full search ±8  (≈ ±128 px at 1080p – fast camera turns)
        level(3, "L4", nil, FlowP(cell: 4, radius: 8, step: 1, useParent: 0, pdiv: 2, pscale: 2, zeroBias: 0.9, lambda: 0))
        median("L4", "L4m")
        // L3 (240x135): refine ±2 around parent + 4 neighbours
        level(2, "L3", flowTex["L4m"], FlowP(cell: 4, radius: 2, step: 1, useParent: 1, pdiv: 2, pscale: 2, zeroBias: 0.9, lambda: 0.02))
        median("L3", "L3m")
        // L2 (480x270): refine ±1
        level(1, "L2", flowTex["L3m"], FlowP(cell: 4, radius: 1, step: 1, useParent: 1, pdiv: 2, pscale: 2, zeroBias: 0.9, lambda: 0.02))
        median("L2", "L2m")
        // L1 (960x540): refine ±1, then sub-pixel ±0.5
        level(0, "L1", flowTex["L2m"], FlowP(cell: 4, radius: 1, step: 1, useParent: 1, pdiv: 2, pscale: 2, zeroBias: 0.9, lambda: 0.02))
        median("L1", "L1m")
        level(0, "L1r", flowTex["L1m"], FlowP(cell: 4, radius: 1, step: 0.5, useParent: 1, pdiv: 1, pscale: 1, zeroBias: 0.95, lambda: 0.01))
        e.endEncoding()
    }

    struct FinP { var flowScale: Float; var errLo: Float; var errHi: Float; var staticThr: Float; var textErr: Float; var useGen: Int32; var protect: Int32; var t: Float }

    private func encodeEdges(_ cb: MTLCommandBuffer, _ a: Slot, _ b: Slot) {
        let e = cb.makeComputeCommandEncoder()!
        e.setTexture(a.tex.y, index: 0); e.setTexture(b.tex.y, index: 1)
        e.setTexture(edgeHist[edgeIdx], index: 2); e.setTexture(edgeHist[1 - edgeIdx], index: 3)
        run(e, "staticEdges", FW, FH)
        e.endEncoding()
        edgeIdx = 1 - edgeIdx
    }

    private func encodeFinal(_ cb: MTLCommandBuffer, _ a: Slot, _ b: Slot, gen: MTLTexture?, out: MTLTexture, protect: Bool, hybrid: Bool = false, t: Float = 0.5, extrap: Bool = false) {
        let e = cb.makeComputeCommandEncoder()!
        e.setTexture(a.tex.y, index: 0); e.setTexture(a.tex.uv, index: 1)
        e.setTexture(b.tex.y, index: 2); e.setTexture(b.tex.uv, index: 3)
        e.setTexture(flowTex["L1r"]!, index: 4)
        e.setTexture(gen ?? out, index: 5)
        e.setTexture(out, index: 6)
        e.setTexture(edgeHist[edgeIdx], index: 7)
        var p = FinP(flowScale: 2, errLo: hybrid ? 0.025 : 0.04, errHi: hybrid ? 0.07 : 0.12, staticThr: 2.0 / 255, textErr: 0.06,
                     useGen: extrap ? 3 : (gen == nil ? 0 : (hybrid ? 2 : 1)), protect: protect ? 1 : 0, t: t)
        e.setBytes(&p, length: MemoryLayout<FinP>.stride, index: 0)
        run(e, "finalize", FW, FH)
        e.endEncoding()
    }

    struct StripP { var off1: Float; var off2: Float; var seam1: Float; var seam2: Float; var full: Int32 }

    private func encodeStrips(_ cb: MTLCommandBuffer, out: MTLTexture) {
        let e = cb.makeComputeCommandEncoder()!
        for k in 0..<3 { e.setTexture(vtDstTex[k].y, index: 2 * k); e.setTexture(vtDstTex[k].uv, index: 2 * k + 1) }
        e.setTexture(out, index: 6)
        var p = StripP(off1: Float(stripOffsets[1]), off2: Float(stripOffsets[2]), seam1: 390, seam2: 690, full: vtDstTex[0].fullRange ? 1 : 0)
        e.setBytes(&p, length: MemoryLayout<StripP>.stride, index: 0)
        run(e, "stripComposite", FW, FH)
        e.endEncoding()
    }

    private func runVT(_ a: Slot, _ b: Slot, t: Float = 0.5) -> Bool {
        let g = DispatchGroup()
        let lk = NSLock(); var ok = true
        for k in 0..<3 {
            guard let src = VTFrameProcessorFrame(buffer: b.strips[k], presentationTimeStamp: CMTime(value: 600 * b.index, timescale: 600)),
                  let prv = VTFrameProcessorFrame(buffer: a.strips[k], presentationTimeStamp: CMTime(value: 600 * a.index, timescale: 600)),
                  let dst = VTFrameProcessorFrame(buffer: vtDst[k], presentationTimeStamp: CMTime(value: 600 * a.index + Int64(Double(t) * 600 * Double(b.index - a.index)), timescale: 600)),
                  let prm = VTLowLatencyFrameInterpolationParameters(sourceFrame: src, previousFrame: prv, interpolationPhase: [t], destinationFrames: [dst])
            else { return false }
            g.enter()
            vtProcs[k].process(parameters: prm) { _, err in
                if let err { lk.lock(); ok = false; lk.unlock(); log("VT error \(err)") }
                g.leave()
            }
        }
        g.wait()
        return ok
    }

    private func ensureMFX() -> Bool {
        if mfxTried { return mfxAvailable }
        mfxTried = true
        guard MTLFXFrameInterpolatorDescriptor.supportsDevice(device) else { log("MetalFX FI: device unsupported"); return false }
        let d = MTLFXFrameInterpolatorDescriptor()
        d.colorTextureFormat = .rgba16Float
        d.outputTextureFormat = .rgba16Float
        d.depthTextureFormat = .depth32Float
        d.motionTextureFormat = .rg16Float
        d.inputWidth = FW; d.inputHeight = FH
        d.outputWidth = FW; d.outputHeight = FH
        guard let fi = d.makeFrameInterpolator(device: device) else { log("MetalFX FI: creation failed"); return false }
        let dd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: FW, height: FH, mipmapped: false)
        dd.usage = fi.depthTextureUsage.union(.renderTarget); dd.storageMode = .private
        let md = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg16Float, width: FW, height: FH, mipmapped: false)
        md.usage = fi.motionTextureUsage.union([.shaderWrite, .shaderRead]); md.storageMode = .private
        guard let depth = device.makeTexture(descriptor: dd), let motion = device.makeTexture(descriptor: md) else { return false }
        // constant depth – a capture has no depth information
        let cb = queue.makeCommandBuffer()!
        let rp = MTLRenderPassDescriptor()
        rp.depthAttachment.texture = depth
        rp.depthAttachment.loadAction = .clear
        rp.depthAttachment.clearDepth = 0.5
        rp.depthAttachment.storeAction = .store
        cb.makeRenderCommandEncoder(descriptor: rp)!.endEncoding()
        cb.commit(); cb.waitUntilCompleted()
        mfx = fi; mfxDepth = depth; mfxMotion = motion
        mfxAvailable = true
        log("MetalFX FI ready; color usage \(fi.colorTextureUsage.rawValue) out usage \(fi.outputTextureUsage.rawValue)")
        return true
    }

    private func encodeMFX(_ cb: MTLCommandBuffer, _ a: Slot, _ b: Slot, out: MTLTexture, uv: Bool) {
        guard let fi = mfx, let motion = mfxMotion else { return }
        let e = cb.makeComputeCommandEncoder()!
        e.setTexture(flowTex["L1r"]!, index: 0); e.setTexture(motion, index: 1)
        var sc = SIMD2<Float>(2, uv ? 1 : 0)
        e.setBytes(&sc, length: 8, index: 0)
        run(e, "flowToMotion", FW, FH)
        e.endEncoding()
        fi.colorTexture = b.rgb!.tex
        fi.prevColorTexture = a.rgb!.tex
        fi.depthTexture = mfxDepth
        fi.motionTexture = motion
        fi.outputTexture = out
        fi.motionVectorScaleX = 1
        fi.motionVectorScaleY = 1
        fi.deltaTime = Float(max(b.pts - a.pts, 0.001))
        fi.nearPlane = 0.1; fi.farPlane = 1000
        fi.fieldOfView = 60; fi.aspectRatio = Float(FW) / Float(FH)
        fi.jitterOffsetX = 0; fi.jitterOffsetY = 0
        fi.shouldResetHistory = false
        fi.encode(commandBuffer: cb)
    }

    // ------------------------------------------------ per unique frame

    /// Generates the frame at phase t between a and b. Prep + flow + edges must already be queued.
    private func generate(_ mode: GenMode, _ a: Slot, _ b: Slot, t: Float = 0.5, protect: Bool, mfxUV: Bool) -> RGBTex? {
        var mode = mode
        if mode == .metalFX && abs(t - 0.5) > 0.01 { mode = .metalFlow }   // MetalFX only does the midpoint
        switch mode {
        case .metalFlow:
            let out = pool.take()
            let cb = queue.makeCommandBuffer()!
            encodeFinal(cb, a, b, gen: nil, out: out.tex, protect: protect, t: t)
            cb.commit(); cb.waitUntilCompleted()
            return cb.error == nil ? out : nil
        case .metalFX:
            guard ensureMFX() else { return nil }
            let g = pool.take(), out = pool.take()
            let cb = queue.makeCommandBuffer()!
            encodeMFX(cb, a, b, out: g.tex, uv: mfxUV)
            encodeFinal(cb, a, b, gen: g.tex, out: out.tex, protect: protect, t: t)
            cb.commit(); cb.waitUntilCompleted()
            if let e = cb.error { log("MFX GPU error \(e)"); return nil }
            return out
        case .videoToolbox, .hybrid:
            guard vtAvailable, runVT(a, b, t: t) else { return nil }
            let g = pool.take(), out = pool.take()
            let cb = queue.makeCommandBuffer()!
            encodeStrips(cb, out: g.tex)
            encodeFinal(cb, a, b, gen: g.tex, out: out.tex, protect: protect, hybrid: mode == .hybrid, t: t)
            cb.commit(); cb.waitUntilCompleted()
            return cb.error == nil ? out : nil
        }
    }

    private func process(_ b: Slot) {
        defer { pendLock.lock(); pending -= 1; pendLock.unlock() }
        let s = settings.get()
        display.marginMs = max(0, (s.delay * 60).rounded() - 1) * 16.7
        let t0 = CACurrentMediaTime()
        b.rgb = pool.take()
        let a = prev
        pprev = prev
        prev = b

        // how many 60 Hz refreshes this game frame covered (2 = normal 30 fps, 3 = a 50 ms hitch)
        var n = 1
        if let a { n = Int(((b.pts - a.pts) * 60).rounded()) }
        let consecutive = a.map { b.index == $0.index + 1 } ?? false
        if n < 1 || n > 6 || !consecutive { n = 1 }

        pendLock.lock(); let backlog = pending; pendLock.unlock()
        var doGen = s.genEnabled && n >= 2 && n <= 4 && a != nil
        if doGen && backlog > 1 { doGen = false; stats.with { $0.skipped += 1 } }

        if s.lowLatency { processLowLatency(b, a: a, n: n, doGen: doGen, s: s, t0: t0); return }

        var mode = s.mode
        if (mode == .videoToolbox || mode == .hybrid) && !vtAvailable { mode = .metalFlow }
        if mode == .metalFX && !ensureMFX() { mode = .metalFlow }

        let cb = queue.makeCommandBuffer()!
        encodePrep(cb, b)
        if doGen, let a { encodeFlow(cb, a, b); encodeEdges(cb, a, b) }
        let realTex = b.rgb
        cb.addCompletedHandler { [weak self] _ in self?.setLastReal(realTex) }
        cb.commit()

        var frames: [DisplayQueue.Item] = []
        var firstGen: RGBTex? = nil
        if n >= 2, let a {
            for k in 1..<n {
                var o: RGBTex? = nil
                // stay real-time: only generate while we are inside the frame budget
                let elapsed = CACurrentMediaTime() - t0
                let fullBudget = Double(n) / 60.0 - 0.012          // room for Apple ML
                let fastBudget = Double(n) / 60.0 - 0.004          // room for Metal flow only
                if doGen && elapsed < fastBudget {
                    // Apple ML takes ~57 ms at phases other than 0.5 on M1 -> use Metal flow for those
                    let m: GenMode = (n == 2 && elapsed < fullBudget) ? mode : .metalFlow
                    o = generate(m, a, b, t: Float(k) / Float(n), protect: s.protect, mfxUV: s.mfxUV)
                    if o == nil { stats.with { $0.genFailed += 1 } } else { stats.with { $0.generated += 1 } }
                } else if doGen { stats.with { $0.skipped += 1 } }
                if firstGen == nil { firstGen = o }
                if n == 3 { hitchTimes.append(String(format: "k%d@%.1fms%@", k, elapsed * 1000, o == nil ? "x" : "")) }
                // no generated frame -> repeat the previous real frame (exactly like the original 30 fps)
                frames.append(o.map { .init(tex: $0, generated: true) } ?? .init(tex: a.rgb!, generated: false))
            }
            if n == 3 { log("hitch: 50 ms game frame -> \(frames.filter { $0.generated }.count) generated " + hitchTimes.joined(separator: " ")); hitchTimes = [] }
        }
        cb.waitUntilCompleted()
        if let err = cb.error { log("GPU error: \(err)") }
        frames.append(.init(tex: b.rgb!, generated: false))
        let a0 = a?.pts ?? b.pts
        for i in frames.indices { frames[i].cap = a0 + (b.pts - a0) * Double(i + 1) / Double(frames.count) }
        stats.with { $0.procMs = $0.procMs * 0.9 + (CACurrentMediaTime() - b.pts) * 1000 * 0.1 }
        display.push(enhance(frames, mode: s.enhance))
        let enhFlag = dumpFlag.deletingLastPathComponent().appendingPathComponent("enhdump")
        if FileManager.default.fileExists(atPath: enhFlag.path) {
            try? FileManager.default.removeItem(at: enhFlag)
            let item = DisplayQueue.Item(tex: b.rgb!, generated: false)
            let f1 = enhance([item], mode: 1), f2 = enhance([item], mode: 2)
            dump([("e0_none", b.rgb!.tex), ("e1_fxaa", f1[0].tex.tex), ("e2_ss4k", f2[0].tex.tex)])
        }
        let ms = (CACurrentMediaTime() - t0) * 1000
        if doGen { stats.with { $0.genMs = $0.genMs * 0.9 + ms * 0.1 } }

        if doGen, let a, let out = firstGen, FileManager.default.fileExists(atPath: dumpFlag.path) {
            try? FileManager.default.removeItem(at: dumpFlag)
            var set: [(String, MTLTexture)] = [("1_prev", a.rgb!.tex), ("5_cur", b.rgb!.tex)]
            set.append(("\(mode.rawValue + 1)_gen_mode\(mode.rawValue)", out.tex))
            var keep: [RGBTex] = []
            for m in [GenMode.videoToolbox, .metalFX, .metalFlow, .hybrid] where m != mode {
                if let o = generate(m, a, b, t: 1.0 / Float(n), protect: s.protect, mfxUV: s.mfxUV) { keep.append(o); set.append(("\(m.rawValue + 1)_gen_mode\(m.rawValue)", o.tex)) }
            }
            if let o = generate(mode, a, b, t: 1.0 / Float(n), protect: false, mfxUV: s.mfxUV) { keep.append(o); set.append(("9_gen_mode\(mode.rawValue)_noprotect", o.tex)) }
            dump(set)
        }

        // Ground-truth test: interpolate pprev -> b, compare with the real middle frame a.
        let evalFlag = dumpFlag.deletingLastPathComponent().appendingPathComponent("eval")
        if let a, let pp = pprevForEval, pp.index + 1 == a.index, a.index + 1 == b.index,
           FileManager.default.fileExists(atPath: evalFlag.path) {
            try? FileManager.default.removeItem(at: evalFlag)
            var set: [(String, MTLTexture)] = [("0_truth", a.rgb!.tex)]
            var keep: [RGBTex] = []
            for m in [GenMode.videoToolbox, .metalFX, .metalFlow, .hybrid] {
                let cbf = queue.makeCommandBuffer()!
                encodeFlow(cbf, pp, b); cbf.commit()
                if let o = generate(m, pp, b, protect: s.protect, mfxUV: s.mfxUV) { keep.append(o); set.append(("e_mode\(m.rawValue)", o.tex)) }
            }
            set.append(("e_blend_prev", pp.rgb!.tex)); set.append(("e_blend_next", b.rgb!.tex))
            dump(set)
        }
        pprevForEval = a
    }
    private var pprevForEval: Slot?

    /// Low-latency mode: the real frame goes to the screen immediately, then a frame predicted
    /// from the A->B motion follows one refresh later (no waiting for the next game frame).
    private func setLastReal(_ t: RGBTex?) { lastLock.lock(); lastReal = t; lastLock.unlock() }

    private func processLowLatency(_ b: Slot, a: Slot?, n: Int, doGen: Bool, s: SettingsSnapshot, t0: Double) {
        let cb = queue.makeCommandBuffer()!
        encodePrep(cb, b)
        cb.commit(); cb.waitUntilCompleted()
        setLastReal(b.rgb)
        display.push(enhance([.init(tex: b.rgb!, generated: false, cap: b.pts)], mode: s.enhance))
        guard doGen, let a else { return }
        let out = pool.take()
        let cb2 = queue.makeCommandBuffer()!
        encodeFlow(cb2, a, b); encodeEdges(cb2, a, b)
        // A->B covered n refreshes; predict one refresh ahead
        encodeFinal(cb2, a, b, gen: nil, out: out.tex, protect: s.protect, t: 1.0 / Float(n), extrap: true)
        cb2.commit(); cb2.waitUntilCompleted()
        if cb2.error != nil { stats.with { $0.genFailed += 1 }; return }
        display.push(enhance([.init(tex: out, generated: true, cap: b.pts + 1.0 / 60)], mode: s.enhance))
        if FileManager.default.fileExists(atPath: dumpFlag.path) {
            try? FileManager.default.removeItem(at: dumpFlag)
            dump([("ll_1_prev", a.rgb!.tex), ("ll_2_cur", b.rgb!.tex), ("ll_3_predicted", out.tex)])
        }
        let ms = (CACurrentMediaTime() - t0) * 1000
        stats.with { $0.generated += 1; $0.genMs = $0.genMs * 0.9 + ms * 0.1 }
    }
    private var hitchTimes: [String] = []

    var mfxTriedPublic: Bool { mfxTried }

    private func ensureSpatial() -> Bool {
        if spatialTried { return spatial != nil }
        spatialTried = true
        let d = MTLFXSpatialScalerDescriptor()
        d.inputWidth = FW; d.inputHeight = FH; d.outputWidth = FW * 2; d.outputHeight = FH * 2
        d.colorTextureFormat = .rgba16Float; d.outputTextureFormat = .rgba16Float
        d.colorProcessingMode = .perceptual
        guard let sc = d.makeSpatialScaler(device: device) else { log("MetalFX spatial unavailable"); return false }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: FW * 2, height: FH * 2, mipmapped: false)
        td.usage = [sc.outputTextureUsage, .shaderRead]; td.storageMode = .private
        big4K = device.makeTexture(descriptor: td)
        spatial = sc
        return big4K != nil
    }

    /// Applies the selected "4K look" filter; returns new textures (originals stay untouched).
    private func enhance(_ frames: [DisplayQueue.Item], mode: Int) -> [DisplayQueue.Item] {
        guard mode != 0, !frames.isEmpty else { return frames }
        if mode == 2 && !ensureSpatial() { return frames }
        let t0 = CACurrentMediaTime()
        let cb = queue.makeCommandBuffer()!
        var done: [ObjectIdentifier: RGBTex] = [:]
        var out: [DisplayQueue.Item] = []
        for f in frames {
            if let e = done[ObjectIdentifier(f.tex)] { out.append(.init(tex: e, generated: f.generated, cap: f.cap)); continue }
            let o = pool.take()
            if mode == 1 {
                let e = cb.makeComputeCommandEncoder()!
                e.setTexture(f.tex.tex, index: 0); e.setTexture(o.tex, index: 1)
                run(e, "fxaa", FW, FH); e.endEncoding()
            } else if let sc = spatial, let big = big4K {
                sc.colorTexture = f.tex.tex; sc.outputTexture = big
                sc.inputContentWidth = FW; sc.inputContentHeight = FH
                sc.encode(commandBuffer: cb)
                let e = cb.makeComputeCommandEncoder()!
                e.setTexture(big, index: 0); e.setTexture(f.tex.tex, index: 1); e.setTexture(o.tex, index: 2)
                run(e, "downFrom4K", FW, FH); e.endEncoding()
            }
            done[ObjectIdentifier(f.tex)] = o
            out.append(.init(tex: o, generated: f.generated, cap: f.cap))
        }
        cb.commit(); cb.waitUntilCompleted()
        let ms = (CACurrentMediaTime() - t0) * 1000
        stats.with { $0.enhanceMs = $0.enhanceMs * 0.9 + ms * 0.1 }
        return out
    }
}
