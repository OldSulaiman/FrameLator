import AVFoundation
import CoreVideo
import CoreAudio

struct DeviceInfo: Hashable, Identifiable {
    let id: String      // uniqueID (video / audio in) or CoreAudio UID (audio out)
    let name: String
}

enum Devices {
    static func video() -> [DeviceInfo] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .builtInWideAngleCamera, .continuityCamera], mediaType: .video, position: .unspecified)
            .devices.map { DeviceInfo(id: $0.uniqueID, name: $0.localizedName) }
    }
    static func audioIn() -> [DeviceInfo] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
            .devices.map { DeviceInfo(id: $0.uniqueID, name: $0.localizedName) }
    }
    /// Output devices (speakers, headphones, HDMI/DisplayPort audio …) via CoreAudio.
    static func audioOut() -> [DeviceInfo] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        var out: [DeviceInfo] = []
        for id in ids {
            var sa = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            var ssz: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &sa, 0, nil, &ssz) == noErr, ssz > 0 else { continue }
            guard let uid = cfString(id, kAudioDevicePropertyDeviceUID), let name = cfString(id, kAudioObjectPropertyName) else { continue }
            out.append(DeviceInfo(id: uid, name: name))
        }
        return out
    }
    private static func cfString(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v: Unmanaged<CFString>?
        var sz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &sz, &v) == noErr, let v else { return nil }
        return v.takeRetainedValue() as String
    }
}

final class Capture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    private var session = AVCaptureSession()
    private var audioSession = AVCaptureSession()
    private var preview: AVCaptureAudioPreviewOutput?
    let queue = DispatchQueue(label: "capture", qos: .userInteractive)
    private let control = DispatchQueue(label: "capture-control")
    var onFrame: ((CVPixelBuffer, Double) -> Void)?
    var onDelay: ((Double) -> Void)?
    var onStatus: ((String) -> Void)?
    /// the card's sound as sample buffers (for recording)
    var onAudio: ((CMSampleBuffer) -> Void)?
    private let audioQ = DispatchQueue(label: "capture-audio", qos: .userInitiated)
    private(set) var deviceName = "—"
    private(set) var audioName = "—"

    /// Empty id = automatic (the capture card). audioIn "none" = no sound.
    func apply(video: String, audioIn: String, audioOut: String, volume: Float) {
        control.async { self.restart(video: video, audioIn: audioIn, audioOut: audioOut, volume: volume) }
    }

    func setVolume(_ v: Float) { control.async { self.preview?.volume = v } }
    func setOutput(_ uid: String) { control.async { self.preview?.outputDeviceUniqueID = uid.isEmpty ? nil : uid } }

    private func restart(video: String, audioIn: String, audioOut: String, volume: Float) {
        if session.isRunning { session.stopRunning() }
        if audioSession.isRunning { audioSession.stopRunning() }
        session = AVCaptureSession()
        audioSession = AVCaptureSession()
        preview = nil
        do { try startVideo(video) } catch { deviceName = "—"; onStatus?("خطأ في مصدر الصورة: \(error)") }
        startAudio(audioIn, out: audioOut, volume: volume)
    }

    private func pickVideo(_ id: String) -> AVCaptureDevice? {
        let devs = AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .builtInWideAngleCamera, .continuityCamera], mediaType: .video, position: .unspecified).devices
        if !id.isEmpty, let d = devs.first(where: { $0.uniqueID == id }) { return d }
        let ext = devs.filter { $0.deviceType == .external }
        return ext.first(where: { $0.localizedName.lowercased().contains("mirabox") })
            ?? ext.first(where: { let n = $0.localizedName.lowercased(); return !n.contains("camo") && !n.contains("obs") })
    }

    private func startVideo(_ id: String) throws {
        guard let dev = pickVideo(id) else { throw NSError(domain: "FrameLator", code: 1, userInfo: [NSLocalizedDescriptionKey: "ما لقيت كرت الكابتشر"]) }
        deviceName = dev.localizedName
        session.beginConfiguration()
        session.addInput(try AVCaptureDeviceInput(device: dev))
        // 1920x1080 (420v preferred) at the highest rate
        let fmts = dev.formats.filter { let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription); return d.width == 1920 && d.height == 1080 }
        let fmt = fmts.filter { CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange }
            .max { ($0.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0) < ($1.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0) }
            ?? fmts.first
        if let fmt {
            try dev.lockForConfiguration()
            dev.activeFormat = fmt
            if let best = fmt.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
                dev.activeVideoMinFrameDuration = best.minFrameDuration
                dev.activeVideoMaxFrameDuration = best.minFrameDuration
            }
            dev.unlockForConfiguration()
        } else {
            onStatus?("\(dev.localizedName) ما يدعم 1920×1080، والبرنامج يحتاجها")
        }
        let out = AVCaptureVideoDataOutput()
        out.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: 1920,
            kCVPixelBufferHeightKey as String: 1080,
        ]
        out.alwaysDiscardsLateVideoFrames = false
        out.setSampleBufferDelegate(self, queue: queue)
        session.addOutput(out)
        session.commitConfiguration()
        session.startRunning()
        log("capture: \(dev.localizedName) fmt \(String(describing: fmt))")
    }

    private func startAudio(_ id: String, out: String, volume: Float) {
        guard id != "none" else { audioName = "بدون صوت"; return }
        let devs = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
        // automatic = the capture card's audio, never the Mac microphone
        let adev = id.isEmpty
            ? (devs.first(where: { $0.localizedName.lowercased().contains("mirabox") }) ?? devs.first(where: { $0.localizedName.lowercased().contains("capture") }))
            : devs.first(where: { $0.uniqueID == id })
        guard let adev else { audioName = "—"; log("audio: none found; available: \(devs.map(\.localizedName))"); return }
        do {
            audioSession.beginConfiguration()
            audioSession.addInput(try AVCaptureDeviceInput(device: adev))
            let p = AVCaptureAudioPreviewOutput()
            p.volume = volume
            if !out.isEmpty { p.outputDeviceUniqueID = out }
            audioSession.addOutput(p)
            let tap = AVCaptureAudioDataOutput()
            tap.setSampleBufferDelegate(self, queue: audioQ)
            if audioSession.canAddOutput(tap) { audioSession.addOutput(tap) }
            audioSession.commitConfiguration()
            audioSession.startRunning()
            preview = p
            audioName = adev.localizedName
            log("audio: \(adev.localizedName) -> \(out.isEmpty ? "default output" : out)")
        } catch {
            audioName = "—"
            onStatus?("خطأ في مصدر الصوت: \(error.localizedDescription)")
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureAudioDataOutput { onAudio?(sb); return }
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        var t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb))
        let now = CACurrentMediaTime()
        if !t.isFinite || abs(t - now) > 0.5 { t = now }   // fall back to arrival time
        onDelay?(now - t)
        onFrame?(pb, t)
    }
}
