import Foundation
import Vision
import CoreGraphics

/// Reads the text in the picture with Apple Vision.
final class VisionRecognizer: TextRecognizer, @unchecked Sendable {
    func maxDimension() -> UInt32 { 4000 }

    func recognize(bgra: Data, width: UInt32, height: UInt32) -> [OcrWord] {
        let w = Int(width), h = Int(height)
        guard w > 0, h > 0, bgra.count >= w * h * 4 else { return [] }
        // grey (dark text on light): one channel is enough, as on the desktop
        var grey = [UInt8](repeating: 0, count: w * h)
        bgra.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            let b = p.bindMemory(to: UInt8.self)
            for i in 0..<(w * h) { grey[i] = b[i * 4] }
        }
        guard let provider = CGDataProvider(data: Data(grey) as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return [] }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.recognitionLanguages = ["en-US"]
        req.usesLanguageCorrection = true
        do { try VNImageRequestHandler(cgImage: image, options: [:]).perform([req]) } catch { return [] }
        var words: [OcrWord] = []
        for (lineNo, obs) in (req.results ?? []).enumerated() {
            guard let best = obs.topCandidates(1).first else { continue }
            let text = best.string
            let b = obs.boundingBox
            let lx = b.origin.x * Double(w), ly = (1 - b.origin.y - b.size.height) * Double(h)
            let lw = b.size.width * Double(w), lh = b.size.height * Double(h)
            let total = Double(max(text.count, 1))
            var pos = 0
            for part in text.split(separator: " ", omittingEmptySubsequences: false) {
                let len = part.count
                if len > 0 {
                    words.append(OcrWord(line: UInt32(lineNo), text: String(part),
                                         x: lx + lw * Double(pos) / total, y: ly,
                                         w: lw * Double(len) / total, h: lh))
                }
                pos += len + 1
            }
        }
        return words
    }
}

/// Forwards the engine's events to the page.
final class TranslationListener: EngineListener, @unchecked Sendable {
    weak var host: TranslationHost?
    private var lastScreen: String?
    func onTranslation(line: TranslatedLine) {
        if !line.en.isEmpty { log("translate: [\(line.area)] \(line.en) => \(line.text)\(line.error.map { " ERR \($0)" } ?? "")") }
        host?.emitRaw("translation", line.json)
        host?.noteLine()
    }
    func onScreen(layoutJson: String?) {
        if (layoutJson == nil) != (lastScreen == nil) { log("translate: game page: \(layoutJson == nil ? "closed" : "shown")") }
        lastScreen = layoutJson
        host?.emitRaw("screen", layoutJson ?? "null")
    }
    func onStatus(message: String) { log("translate: status: \(message)"); host?.emit("status-msg", message) }
    func onEvent(name: String, json: String) { host?.emitRaw(name, json.isEmpty ? "null" : json) }
}

/// Runs the translation core: feeds it the game's real frames and talks to the page.
final class TranslationHost {
    let engine: Engine
    weak var pipeline: Pipeline?
    /// (event name, JSON payload) to the page
    var emitToPage: ((String, String) -> Void)?
    private let listener = TranslationListener()
    private let readQ = DispatchQueue(label: "translation-read", qos: .userInitiated)
    private var running = false
    private(set) var dataDir: URL

    init() throws {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let base = support.appendingPathComponent("FrameLator/Translation")
        // first start under the new name: a copy of the settings, memory and models (the old ones stay)
        let old = support.appendingPathComponent("FrameGen/VITranslator")
        if !fm.fileExists(atPath: base.path), fm.fileExists(atPath: old.path) {
            try? fm.createDirectory(at: base.deletingLastPathComponent(), withIntermediateDirectories: true)
            do { try fm.copyItem(at: old, to: base) } catch { log("copy of the old translation data: \(error)") }
        }
        try FileManager.default.createDirectory(at: base.appendingPathComponent("db"), withIntermediateDirectories: true)
        dataDir = base
        engine = try Engine(dataDir: base.path, dbDir: base.appendingPathComponent("db").path,
                            recognizer: VisionRecognizer(), listener: listener)
        listener.host = self
    }

    func start() {
        let cfg = configObject()
        let lang = (cfg["target_lang"] as? String) ?? "ar"
        let game = engine.game().isEmpty ? "gta6" : engine.game()
        do { try engine.prepare(game: game, language: lang) } catch { log("translate: prepare: \(error)") }
        guard !running else { return }
        running = true
        readQ.async { self.loop() }
    }

    /// The engine paces itself: it says how long to wait before the next frame.
    private func loop() {
        while running {
            var waitMs: UInt64 = 250
            autoreleasepool {
                if let f = pipeline?.latestRGBA() {
                    do { waitMs = try engine.processFrame(rgba: f.data, width: UInt32(f.w), height: UInt32(f.h)) }
                    catch { log("translate: frame: \(error)"); waitMs = 500 }
                } else {
                    waitMs = (try? engine.noPicture()) ?? 500
                }
            }
            Thread.sleep(forTimeInterval: Double(min(max(waitMs, 15), 2000)) / 1000)
        }
    }

    func snapshot() throws -> String {
        guard let f = pipeline?.latestRGBA() else { throw NSError(domain: "FrameLator", code: 2, userInfo: [NSLocalizedDescriptionKey: "No picture"]) }
        return try engine.takeSnapshot(rgba: f.data, width: UInt32(f.w), height: UInt32(f.h))
    }

    func configObject() -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(engine.configJson().utf8))) as? [String: Any] ?? [:]
    }

    // --- events to the page
    private(set) var lines = 0
    func noteLine() { lines += 1 }
    func emitRaw(_ name: String, _ json: String) { emitToPage?(name, json) }
    func emit(_ name: String, _ value: Any) {
        if let d = try? JSONSerialization.data(withJSONObject: [value], options: [.fragmentsAllowed]),
           let s = String(data: d, encoding: .utf8) {
            emitToPage?(name, String(s.dropFirst().dropLast()))   // the value alone
        }
    }
}
