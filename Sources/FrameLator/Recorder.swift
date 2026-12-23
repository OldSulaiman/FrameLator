import AVFoundation
import Metal
import CoreVideo

/// Records what FrameLator shows (60 fps, filters included) with the capture card's sound, to ~/Movies/FrameLator.
final class Recorder {
    private let device: MTLDevice
    private var cache: CVMetalTextureCache!
    private let q = DispatchQueue(label: "recorder", qos: .userInitiated)
    private let lock = NSLock()
    private var writer: AVAssetWriter?
    private var vIn: AVAssetWriterInput?
    private var aIn: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var sessionStart: CMTime?
    private var lastVideo: CMTime = .negativeInfinity
    private(set) var url: URL?
    private(set) var startedAt = 0.0
    private(set) var frames = 0

    var isRecording: Bool { lock.lock(); defer { lock.unlock() }; return writer != nil }

    init(device: MTLDevice) {
        self.device = device
        var c: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &c)
        cache = c
    }

    static var folder: URL {
        let d = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("FrameLator")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static func stamp() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"; return f.string(from: Date())
    }

    func start() throws -> URL {
        let url = Recorder.folder.appendingPathComponent("FrameLator \(Recorder.stamp()).mov")
        let w = try AVAssetWriter(outputURL: url, fileType: .mov)
        let v = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: FW, AVVideoHeightKey: FH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 30_000_000,
                AVVideoExpectedSourceFrameRateKey: 60,
                AVVideoMaxKeyFrameIntervalKey: 120,
            ] as [String: Any],
        ])
        v.expectsMediaDataInRealTime = true
        let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: v, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: FW, kCVPixelBufferHeightKey as String: FH,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ])
        let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000,
        ])
        a.expectsMediaDataInRealTime = true
        guard w.canAdd(v), w.canAdd(a) else { throw NSError(domain: "FrameLator", code: 3, userInfo: [NSLocalizedDescriptionKey: "لا يمكن بدء التسجيل"]) }
        w.add(v); w.add(a)
        guard w.startWriting() else { throw w.error ?? NSError(domain: "FrameLator", code: 4) }
        lock.lock()
        writer = w; vIn = v; aIn = a; adaptor = ad
        sessionStart = nil; lastVideo = .negativeInfinity; frames = 0
        self.url = url; startedAt = CACurrentMediaTime()
        lock.unlock()
        log("recording: \(url.path)")
        return url
    }

    /// A pixel buffer to render the next frame into, with its Metal texture.
    func target() -> (CVPixelBuffer, MTLTexture, CVMetalTexture)? {
        lock.lock(); let pool = adaptor?.pixelBufferPool; lock.unlock()
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let pb else { return nil }
        var t: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, FW, FH, 0, &t) == kCVReturnSuccess,
              let t, let tex = CVMetalTextureGetTexture(t) else { return nil }
        return (pb, tex, t)
    }

    /// `time`: the capture time the picture shows (host clock, like the sound's timestamps).
    func appendVideo(_ pb: CVPixelBuffer, time: Double) {
        q.async {
            self.lock.lock(); defer { self.lock.unlock() }
            guard let w = self.writer, let v = self.vIn, let ad = self.adaptor, w.status == .writing else { return }
            let t = CMTime(seconds: time, preferredTimescale: 60_000)
            guard t > self.lastVideo else { return }
            if self.sessionStart == nil { w.startSession(atSourceTime: t); self.sessionStart = t }
            if v.isReadyForMoreMediaData, ad.append(pb, withPresentationTime: t) { self.lastVideo = t; self.frames += 1 }
        }
    }

    func appendAudio(_ sb: CMSampleBuffer) {
        q.async {
            self.lock.lock(); defer { self.lock.unlock() }
            guard let w = self.writer, let a = self.aIn, let start = self.sessionStart, w.status == .writing else { return }
            guard CMSampleBufferGetPresentationTimeStamp(sb) >= start, a.isReadyForMoreMediaData else { return }
            a.append(sb)
        }
    }

    func stop(_ done: @escaping (URL?, Error?) -> Void) {
        q.async {
            self.lock.lock()
            let w = self.writer, url = self.url, n = self.frames
            self.writer = nil; self.vIn?.markAsFinished(); self.aIn?.markAsFinished()
            self.vIn = nil; self.aIn = nil; self.adaptor = nil
            self.lock.unlock()
            guard let w else { done(nil, nil); return }
            if n == 0 { w.cancelWriting(); try? FileManager.default.removeItem(at: url!); done(nil, NSError(domain: "FrameLator", code: 5, userInfo: [NSLocalizedDescriptionKey: "ما فيه صورة تتسجّل"])); return }
            w.finishWriting { done(w.status == .completed ? url : nil, w.error) }
        }
    }
}
