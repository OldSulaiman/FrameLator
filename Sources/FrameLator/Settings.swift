import Foundation

enum GenMode: Int, Codable, CaseIterable {
    case videoToolbox = 1, metalFX = 2, metalFlow = 3, hybrid = 4
    var name: String {
        switch self {
        case .videoToolbox: return "1 Apple ML (VideoToolbox)"
        case .metalFX:      return "2 MetalFX"
        case .metalFlow:    return "3 Metal Optical Flow"
        case .hybrid:       return "4 Hybrid (sharp Flow + Apple ML)"
        }
    }
}

struct SettingsSnapshot: Codable, Equatable {
    var mode: GenMode = .hybrid
    var genEnabled = true
    var sharpen = true
    var sharpness: Float = 0.35
    var showStats = false              // overlay on the game screen (stats always in the control panel)
    var showMask = false
    var protect = true
    var delay: Double = 0.067          // buffering: 4 frames at 60 Hz (quality > latency)
    var mfxUV = false                  // MetalFX motion vector units experiment
    // colour filters (applied at display time)
    var brightness: Float = 0          // -0.2 ... 0.2
    var contrast: Float = 1            // 0.7 ... 1.4
    var saturation: Float = 1          // 0 ... 2
    var vibrance: Float = 0            // 0 ... 1  (boosts dull colours more than vivid ones)
    var gamma: Float = 1               // 0.7 ... 1.4 (>1 brightens shadows)
    // sources ("" = automatic: the capture card)
    var videoDevice = ""
    var audioDevice = ""               // "none" = no sound
    var audioOut = ""                  // CoreAudio device UID, "" = system default
    var volume: Float = 1
    var muted = false
    var lowLatency = false             // show real frames at once, predict the in-between frame
    var enhance: Int = 0               // 0 off, 1 FXAA, 2 supersample via 4K (MetalFX spatial)
}

final class Settings {
    private let lock = NSLock()
    private var s = SettingsSnapshot()
    private let key = "FrameLatorSettings.v1"
    var onChange: (() -> Void)?
    init() {
        // the settings saved while the app was called FrameGen
        let old = UserDefaults(suiteName: "local.framegen")?.data(forKey: "FrameGenSettings.v1")
        if let d = UserDefaults.standard.data(forKey: key) ?? old, let v = try? JSONDecoder().decode(SettingsSnapshot.self, from: d) { s = v }
    }
    func get() -> SettingsSnapshot { lock.lock(); defer { lock.unlock() }; return s }
    func update(_ f: (inout SettingsSnapshot) -> Void) {
        lock.lock(); f(&s); let v = s; lock.unlock()
        if let d = try? JSONEncoder().encode(v) { UserDefaults.standard.set(d, forKey: key) }
        DispatchQueue.main.async { self.onChange?() }
    }
}

final class Stats {
    private let lock = NSLock()
    var captured = 0, unique = 0, dups = 0, dropped = 0
    var generated = 0, late = 0, genFailed = 0, skipped = 0
    var shown = 0, shownGen = 0
    var genMs: Double = 0
    var enhanceMs: Double = 0
    var procMs: Double = 0           // capture -> frames ready
    var captureMs: Double = 0        // capture timestamp -> arrival in app
    var latencyMs: Double = 0
    var glassMs: Double = 0          // capture timestamp -> actually presented (drawable.presentedTime)        // capture timestamp -> on screen (excl. card + monitor)
    var note = ""
    var signal = "—"
    var raisedBlackCount = 0         // consecutive luma checks with black level >= 26 (double-limited RGB)
    func with(_ f: (Stats) -> Void) { lock.lock(); f(self); lock.unlock() }
}

/// The log and the test flags (dump, eval, cmd): ~/Library/Logs/FrameLator
let debugDir: URL = {
    let d = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/FrameLator")
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}()

final class Log {
    static let shared = Log()
    private let url: URL
    private let q = DispatchQueue(label: "log")
    init() {
        url = debugDir.appendingPathComponent("framelator.log")
        try? "".write(to: url, atomically: true, encoding: .utf8)
    }
    func callAsFunction(_ s: String) {
        let line = String(format: "%.3f ", CFAbsoluteTimeGetCurrent().truncatingRemainder(dividingBy: 1000)) + s + "\n"
        q.async {
            if let h = try? FileHandle(forWritingTo: self.url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
        }
    }
}
let log = Log.shared
