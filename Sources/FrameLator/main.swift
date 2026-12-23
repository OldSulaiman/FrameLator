import AppKit
import SwiftUI
import WebKit
import AVFoundation
import Metal
import QuartzCore

final class GameView: NSView {
    var onKey: ((NSEvent) -> Void)?
    var onDoubleClick: (() -> Void)?
    var hideCursor = false { didSet { window?.invalidateCursorRects(for: self) } }
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) { onKey?(event) }
    override func makeBackingLayer() -> CALayer { CAMetalLayer() }
    override func mouseDown(with e: NSEvent) { if e.clickCount == 2 { onDoubleClick?() } }
    private let blank = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)
    override func resetCursorRects() { if hideCursor { addCursorRect(bounds, cursor: blank) } }
}

final class LineBuffer {
    private var lines: [String] = []
    private let lock = NSLock()
    func add(_ l: String) { lock.lock(); lines.append(l); lock.unlock() }
    func drain() -> [String] { lock.lock(); defer { lock.unlock() }; let l = lines; lines = []; return l }
}

extension AppDelegate: CAMetalDisplayLinkDelegate {
    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        render(update, link)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow!
    var view: GameView!
    var metalLayer: CAMetalLayer!
    var textLayer: CATextLayer!
    let settings = Settings()
    let stats = Stats()
    var pipeline: Pipeline!
    var model: PanelModel!
    var vit: TranslationHost!
    var recorder: Recorder!
    var webui: WebUI!
    var sideHost: NSView!
    var barHost: NSView!
    var sideWidth: NSLayoutConstraint!
    var barHeight: NSLayoutConstraint!
    var sidebarShown = true
    let capture = Capture()
    var renderPS: MTLRenderPipelineState!
    var lastStatT = CACurrentMediaTime()
    var lastTarget = 0.0
    var vsyncCount = 0
    var lastReal = 0.0
    var cbHist = [Int](repeating: 0, count: 10)
    var tsHist = [Int](repeating: 0, count: 10)
    var vsyncT0 = 0.0
    var fpsOut = 0.0, fpsGen = 0.0, fpsIn = 0.0
    var lastShown = 0, lastShownGen = 0, lastUnique = 0
    var message = ""
    var messageUntil = 0.0

    var activity: NSObjectProtocol?
    var ticks = 0

    func applicationDidFinishLaunching(_ n: Notification) {
        // never let macOS nap or throttle us: this is a real-time video app
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled, .idleSystemSleepDisabled],
                                                         reason: "Real-time frame generation")
        do { pipeline = try Pipeline(settings: settings, stats: stats) }
        catch { fatal("Metal init failed: \(error)") }
        model = PanelModel(settings: settings)
        model.refreshDevices()
        recorder = Recorder(device: pipeline.device)
        capture.onAudio = { [weak self] sb in if self?.recorder.isRecording == true { self?.recorder.appendAudio(sb) } }
        do { vit = try TranslationHost() } catch { fatal("محرك الترجمة ما اشتغل: \(error)") }
        buildWindow()
        buildRenderer()
        model.onToggleSidebar = { [weak self] in self?.toggleSidebar() }
        model.onQuit = { NSApp.terminate(nil) }
        model.onFullscreen = { [weak self] in self?.toggleFullscreen() }
        settings.onChange = { [weak self] in self?.model.refresh(); self?.applySources() }
        buildMenu()
        // game keys work whichever window is focused; ⌘-shortcuts go to the menu
        NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main) { [weak self] _ in self?.model.refreshDevices() }
        NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main) { [weak self] _ in self?.model.refreshDevices() }

        AVCaptureDevice.requestAccess(for: .video) { ok in
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                DispatchQueue.main.async {
                    guard ok else { self.flash("No camera permission: System Settings › Privacy & Security › Camera › FrameLator", 3600); return }
                    self.capture.onFrame = { [weak self] pb, t in self?.pipeline.ingest(pb, pts: t) }
                    self.capture.onDelay = { [weak self] d in self?.stats.with { $0.captureMs = $0.captureMs * 0.95 + d * 1000 * 0.05 } }
                    self.capture.onStatus = { [weak self] m in DispatchQueue.main.async { self?.flash(m, 8) } }
                    self.capturePermitted = true
                    self.model.refreshDevices()
                    self.applyTranslatorConfig(self.vit.configObject())
                    self.applySources(force: true)
                    self.vit.pipeline = self.pipeline
                    self.vit.start()
                }
            }
        }
        if !pipeline.vtAvailable { flash("VideoToolbox interpolation unavailable – using Metal flow", 5) }
    }

    /// Behind the picture (the page's own #1b2433)
    static let chassis = NSColor(srgbRed: 27 / 255, green: 36 / 255, blue: 51 / 255, alpha: 1).cgColor

    let windowedStyle: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
    var isFullscreen = false
    var savedFrame = NSRect.zero
    var capturePermitted = false
    var appliedSources = ""

    /// The menu / keys: ask the page, so its own layout follows.
    @objc func toggleFullscreen() {
        webui.web.evaluateJavaScript("setFullscreen(!isFullscreen())", completionHandler: nil)
    }

    /// Called by the page (Tauri's setFullscreen): our own fullscreen, a borderless cover of the screen.
    func setFullscreen(_ on: Bool) {
        guard on != isFullscreen else { return }
        if on {
            let screen = window.screen ?? targetScreen()
            savedFrame = window.frame
            window.styleMask = [.borderless]
            window.setFrame(screen.frame, display: true)
            if NSApp.isActive { NSApp.presentationOptions = [.autoHideMenuBar, .autoHideDock] }
        } else {
            window.styleMask = windowedStyle
            window.title = "FrameLator"
            window.setFrame(savedFrame, display: true)
            NSApp.presentationOptions = []
        }
        isFullscreen = on
        view.hideCursor = on
        window.contentView?.layer?.backgroundColor = on ? NSColor.black.cgColor : AppDelegate.chassis
        window.makeKeyAndOrderFront(nil)
        model?.isFullscreen = on
        log("fullscreen=\(on) frame=\(window.frame)")
    }

    /// Where the page's preview box is (CSS px from the top left of the window's content).
    func placeGame(x: Double, y: Double, w: Double, h: Double, visible: Bool) {
        guard let c = window.contentView else { return }
        let r = NSRect(x: x, y: c.bounds.height - y - h, width: w, height: h)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        view.frame = r.integral
        view.isHidden = !visible
        CATransaction.commit()
    }

    func toggleSidebar() {}
    @objc func toggleSidebarAction() { toggleSidebar() }


    @objc func showSettings() {
        if isFullscreen { toggleFullscreen() }
        webui.web.evaluateJavaScript("setMode('setup')", completionHandler: nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ n: Notification) {
        if (n.object as? NSWindow) === window { NSApp.terminate(nil) }
    }

    func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let app = NSMenu()
        app.addItem(withTitle: "الإعدادات…", action: #selector(showSettings), keyEquivalent: ",").target = self
        app.addItem(withTitle: "إظهار / إخفاء الإعدادات", action: #selector(toggleSidebarAction), keyEquivalent: "s").target = self
        app.addItem(.separator())
        app.addItem(withTitle: "إخفاء FrameLator", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "إغلاق FrameLator", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = app
        let viewItem = NSMenuItem(); main.addItem(viewItem)
        let v = NSMenu(title: "عرض")
        let fs = NSMenuItem(title: "ملء الشاشة", action: #selector(toggleFullscreen), keyEquivalent: "f")
        fs.keyEquivalentModifierMask = [.command, .control]; fs.target = self
        v.addItem(fs)
        viewItem.submenu = v
        NSApp.mainMenu = main
    }

    /// The page's Card tab picks the capture: "device:<name>", the card's sound and its volume.
    func applyTranslatorConfig(_ cfg: [String: Any]) {
        let src = cfg["window_title"] as? String ?? ""
        let vids = Devices.video(), auds = Devices.audioIn()
        var video = ""
        if src.hasPrefix("device:") { let n = String(src.dropFirst(7)); video = vids.first { $0.name == n }?.id ?? "" }
        var audio = ""
        if (cfg["card_sound"] as? Bool) == false { audio = "none" }
        else if let n = cfg["card_sound_input"] as? String, !n.isEmpty { audio = auds.first { $0.name == n }?.id ?? "" }
        let vol = (cfg["card_sound_volume"] as? Double).map { Float($0 / 100) }
        settings.update {
            $0.videoDevice = video
            $0.audioDevice = audio
            if let vol, abs(vol - $0.volume) > 0.005 { $0.volume = vol }
        }
    }

    /// 📸 The picture on screen (filters and colours applied) with the translations drawn over it.
    func takeShot() {
        guard let item = pipeline.display.current else { flash("ما فيه صورة للتصوير"); return }
        var s = settings.get(); s.showMask = false
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: FW, height: FH, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]; d.storageMode = .shared
        guard let tex = pipeline.device.makeTexture(descriptor: d), let cb = pipeline.queue.makeCommandBuffer() else { return }
        encodeDisplay(cb, tex, item, s)
        cb.commit(); cb.waitUntilCompleted()
        var px = [UInt8](repeating: 0, count: FW * FH * 4)
        tex.getBytes(&px, bytesPerRow: FW * 4, from: MTLRegionMake2D(0, 0, FW, FH), mipmapLevel: 0)
        guard let ctx = CGContext(data: &px, width: FW, height: FH, bitsPerComponent: 8, bytesPerRow: FW * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let game = ctx.makeImage() else { return }
        let finish: (CGImage?) -> Void = { overlay in
            let out = CGContext(data: nil, width: FW, height: FH, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            out.draw(game, in: CGRect(x: 0, y: 0, width: FW, height: FH))
            if let overlay { out.draw(overlay, in: CGRect(x: 0, y: 0, width: FW, height: FH)) }
            guard let img = out.makeImage() else { return }
            let dir = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0].appendingPathComponent("FrameLator")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("FrameLator \(Recorder.stamp()).png")
            if let dst = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(dst, img, nil)
                if CGImageDestinationFinalize(dst) {
                    self.webui.emit("status-msg", value: "📸 انحفظت اللقطة: \(url.path)")
                    self.flash("📸 انحفظت اللقطة في Pictures/FrameLator")
                    log("shot: \(url.path)")
                }
            }
        }
        // the translations: the page's drawing over the picture box (its background is see-through)
        guard let c = window.contentView, !view.isHidden, view.frame.width > 2 else { finish(nil); return }
        let f = view.frame
        let conf = WKSnapshotConfiguration()
        conf.rect = NSRect(x: f.minX, y: c.bounds.height - f.maxY, width: f.width, height: f.height)
        conf.snapshotWidth = NSNumber(value: Double(FW) / Double(window.backingScaleFactor))
        conf.afterScreenUpdates = false
        webui.web.takeSnapshot(with: conf) { img, _ in
            finish(img?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        }
    }

    /// 🎥 Starts / stops recording.
    func toggleRecording() {
        if recorder.isRecording {
            recorder.stop { url, err in
                DispatchQueue.main.async {
                    if let url {
                        self.webui.emit("status-msg", value: "🎥 انحفظ الفيديو: \(url.path)")
                        self.flash("🎥 انحفظ الفيديو في Movies/FrameLator")
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } else {
                        self.webui.emit("status-msg", value: "🎥 التسجيل فشل: \(err?.localizedDescription ?? "?")")
                    }
                }
            }
        } else {
            do { _ = try recorder.start(); webui.emit("status-msg", value: "🎥 بدأ التسجيل") }
            catch { webui.emit("status-msg", value: "🎥 ما قدرت أبدأ التسجيل: \(error.localizedDescription)") }
        }
    }

    /// What the FrameLator tab and the sound bar show.
    func fgState() -> [String: Any] {
        let s = settings.get()
        var d = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(s))) as? [String: Any] ?? [:]
        d["bufferFrames"] = Int((s.delay * 60).rounded())
        let rows = (model?.stats ?? []).map { [$0.id, $0.value] }
        return ["s": d, "stats": rows, "fps": fpsOut, "fpsGen": fpsGen, "warning": model?.warning ?? "",
                "rec": recorder.isRecording ? Int(CACurrentMediaTime() - recorder.startedAt) : -1,
                "outputs": (model?.audioOutDevs ?? []).map { [$0.id, $0.name] }]
    }

    /// A change from the FrameLator tab or the sound bar.
    func applyFG(_ patch: [String: Any]) {
        var cur = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(settings.get()))) as? [String: Any] ?? [:]
        for (k, v) in patch where k != "bufferFrames" { cur[k] = v }
        if let b = patch["bufferFrames"] as? Double { cur["delay"] = b / 60 }
        guard let data = try? JSONSerialization.data(withJSONObject: cur),
              let next = try? JSONDecoder().decode(SettingsSnapshot.self, from: data) else { return }
        settings.update { $0 = next }
        // the volume is also the card sound volume in the translator's settings (the Card tab)
        if patch["volume"] != nil { try? vit.engine.updateConfig(patch: "{\"card_sound_volume\": \(Int((next.volume * 100).rounded()))}") }
    }

    /// (Re)starts capture when the chosen sources change.
    func applySources(force: Bool = false) {
        guard capturePermitted else { return }
        let s = settings.get()
        capture.setVolume(s.muted ? 0 : s.volume)
        let key = "\(s.videoDevice)|\(s.audioDevice)"
        if key != appliedSources || force {
            appliedSources = key
            capture.apply(video: s.videoDevice, audioIn: s.audioDevice, audioOut: s.audioOut, volume: s.muted ? 0 : s.volume)
        } else {
            capture.setOutput(s.audioOut)
        }
    }

    func fatal(_ s: String) {
        let a = NSAlert(); a.messageText = "FrameLator"; a.informativeText = s; a.runModal(); exit(1)
    }

    func targetScreen() -> NSScreen {
        let screens = NSScreen.screens
        return screens.first { $0.localizedName.lowercased().contains("gl2480") || $0.localizedName.lowercased().contains("benq") }
            ?? screens.first { $0 != NSScreen.main }
            ?? NSScreen.main!
    }

    func buildWindow() {
        let screen = targetScreen()
        // a normal player window; "fullscreen" is our own borderless cover of the screen (not a macOS
        // fullscreen space), so other apps' overlays can still draw on top
        let start = screen.visibleFrame
        window = NSWindow(contentRect: NSRect(origin: .zero, size: start.size), styleMask: windowedStyle, backing: .buffered, defer: false)
        window.setFrame(start, display: false)   // fills the game screen (global coords)
        window.collectionBehavior = [.managed, .fullScreenNone]
        window.minSize = NSSize(width: 900, height: 500)
        window.delegate = self
        window.title = "FrameLator"
        window.backgroundColor = .black
        window.isOpaque = true
        view = GameView(frame: NSRect(origin: .zero, size: start.size))
        view.wantsLayer = true
        metalLayer = (view.layer as! CAMetalLayer)
        metalLayer.device = pipeline.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.colorspace = nil                       // no colour matching: raw console colours, like a TV
        metalLayer.contentsScale = screen.backingScaleFactor
        metalLayer.drawableSize = CGSize(width: FW, height: FH)
        metalLayer.magnificationFilter = .nearest
        metalLayer.minificationFilter = .linear
        metalLayer.contentsGravity = .resizeAspect
        metalLayer.displaySyncEnabled = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.backgroundColor = NSColor.black.cgColor

        textLayer = CATextLayer()
        textLayer.contentsScale = screen.backingScaleFactor
        textLayer.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)
        textLayer.fontSize = 13
        textLayer.foregroundColor = NSColor.white.cgColor
        textLayer.backgroundColor = NSColor(white: 0, alpha: 0.6).cgColor
        textLayer.cornerRadius = 6
        textLayer.frame = CGRect(x: 16, y: screen.frame.height - 16 - 200, width: 470, height: 200)
        textLayer.isWrapped = true
        metalLayer.isOpaque = true
        // overlay text lives in a sibling layer only while shown, so the game layer can go direct-to-display

        // the page fills the window; the live picture is placed under its
        // preview box (the page reports where that is: placeGame)
        let container = NSView(frame: NSRect(origin: .zero, size: start.size))
        container.wantsLayer = true
        container.layer?.backgroundColor = AppDelegate.chassis
        view.frame = .zero
        view.isHidden = true
        container.addSubview(view)
        webui = WebUI(app: self, vit: vit)
        vit.emitToPage = { [weak self] name, json in self?.webui.emit(name, json: json) }
        webui.web.frame = container.bounds
        webui.web.autoresizingMask = [.width, .height]
        container.addSubview(webui.web)
        window.contentView = container
        window.makeKeyAndOrderFront(nil)
        view.onDoubleClick = { [weak self] in self?.toggleFullscreen() }

        window.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)

        let px = CGSize(width: screen.frame.width * screen.backingScaleFactor, height: screen.frame.height * screen.backingScaleFactor)
        log("screen: \(screen.localizedName) \(px) scale \(screen.backingScaleFactor)")
        if Int(px.width) != FW || Int(px.height) != FH {
            flash("Screen is \(Int(px.width))x\(Int(px.height)) – not pixel-exact 1080p (set BenQ to 1920x1080)", 8)
        }

        // Render on a dedicated high-priority thread paced by the display itself,
        // so UI / overlay work on the main thread can never make us miss a refresh.
        let t = Thread { [weak self] in
            guard let self else { return }
            let dl = CAMetalDisplayLink(metalLayer: self.metalLayer)
            dl.preferredFrameLatency = 1
            dl.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 60, preferred: 60)
            dl.delegate = self
            dl.add(to: .current, forMode: .default)
            self.metalLink = dl
            RunLoop.current.run()
        }
        t.name = "render"
        renderThread = t
        t.qualityOfService = .userInteractive
        t.start()
        let uiTimer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { log("tick: self gone"); return }
            self.ticks += 1
            if self.ticks % 10 == 0 { log("tick \(self.ticks)") }
            self.updateStats(CACurrentMediaTime()); self.pollCommands()
            for l in self.pipeline.display.drainLog() { log("display " + l) }
            for l in self.renderLog.drain() { log(l) }
        }
        RunLoop.main.add(uiTimer, forMode: .common)
    }

    func buildRenderer() {
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = pipeline.library.makeFunction(name: "fsTri")
        d.fragmentFunction = pipeline.library.makeFunction(name: "casFrag")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        renderPS = try! pipeline.device.makeRenderPipelineState(descriptor: d)
    }

    func flash(_ s: String, _ secs: Double = 2.5) {
        message = s; messageUntil = CACurrentMediaTime() + secs
        log("msg: \(s)")
    }

    struct DispP { var sharp: Float; var enable: Int32; var showMask: Int32; var bright: Float; var contrast: Float; var sat: Float; var vib: Float; var gamma: Float }

    var metalLink: CAMetalDisplayLink?
    let presentQ = DispatchQueue(label: "present", qos: .userInteractive)
    var directMode = false

    /// Direct present: each frame goes to the display as soon as it is ready;
    /// the display itself spaces frames >= 1 refresh apart (no display-link lookahead).
    func setDirect(_ on: Bool) {
        directMode = on
        if let t = renderThread { perform(#selector(setLinkPaused(_:)), on: t, with: NSNumber(value: on), waitUntilDone: false) }
        pipeline.display.onPush = on ? { [weak self] frames in
            guard let self else { return }
            self.presentQ.async { for f in frames { self.presentNow(f) } }
        } : nil
        flash(on ? "direct present ON" : "direct present OFF")
    }

    @objc func setLinkPaused(_ v: NSNumber) { metalLink?.isPaused = v.boolValue }
    var renderThread: Thread?

    func presentNow(_ item: DisplayQueue.Item) {
        let s = settings.get()
        guard let drawable = metalLayer.nextDrawable(), let cb = pipeline.queue.makeCommandBuffer() else { return }
        encodeDisplay(cb, drawable.texture, item, s)
        stats.with { $0.shown += 1; if item.generated { $0.shownGen += 1 } }
        if !item.generated {
            let cap = item.cap
            drawable.addPresentedHandler { [weak self] d in
                guard let self, d.presentedTime > 0 else { return }
                let ms = (d.presentedTime - cap) * 1000
                if ms > 0 && ms < 1000 { self.stats.with { $0.glassMs = $0.glassMs * 0.95 + ms * 0.05 } }
            }
        }
        cb.addCompletedHandler { _ in _ = item }
        cb.present(drawable, afterMinimumDuration: 1.0 / 60.0 - 0.0015)
        cb.commit()
    }

    func encodeDisplay(_ cb: MTLCommandBuffer, _ tex: MTLTexture, _ item: DisplayQueue.Item?, _ s: SettingsSnapshot) {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = tex
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        rp.colorAttachments[0].storeAction = .store
        let e = cb.makeRenderCommandEncoder(descriptor: rp)!
        if let item {
            e.setRenderPipelineState(renderPS)
            e.setFragmentTexture(item.tex.tex, index: 0)
            var p = DispP(sharp: s.sharpness, enable: s.sharpen ? 1 : 0, showMask: s.showMask ? 1 : 0, bright: s.brightness, contrast: s.contrast, sat: s.saturation, vib: s.vibrance, gamma: s.gamma)
            e.setFragmentBytes(&p, length: MemoryLayout<DispP>.stride, index: 0)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        e.endEncoding()
    }
    var aheadAvg = 0.0, pickAvg = 0.0
    let renderLog = LineBuffer()

    func render(_ update: CAMetalDisplayLink.Update, _ link: CAMetalDisplayLink) {
        let s = settings.get()
        let target = update.targetPresentationTimestamp
        let dtLink = target - lastTarget
        // a refresh was missed: consume the frame that should have been on screen, stay in sync
        if lastTarget > 0 && dtLink > 1.5 / 60.0 {
            let missed = Int((dtLink * 60).rounded()) - 1
            for _ in 0..<min(missed, 3) { _ = pipeline.display.pick(at: target) }
            renderLog.add(String(format: "vsync gap %.1fms -> skipped %d", dtLink * 1000, missed))
        }
        lastTarget = target
        let (item, changed) = pipeline.display.pick(at: target)
        let nowR = CACurrentMediaTime()
        aheadAvg = aheadAvg * 0.97 + (target - nowR) * 1000 * 0.03
        if changed, let item { pickAvg = pickAvg * 0.97 + (nowR - item.cap) * 1000 * 0.03 }
        if Int(nowR * 60) % 300 == 0 { renderLog.add(String(format: "render: ahead %.1fms pick-lat %.1fms frameLatency %.0f", aheadAvg, pickAvg, link.preferredFrameLatency)) }
        if changed, let item {
            let lat = (target - item.cap) * 1000
            stats.with { $0.shown += 1; if item.generated { $0.shownGen += 1 }; if lat > 0 && lat < 1000 { $0.latencyMs = $0.latencyMs * 0.97 + lat * 0.03 } }
        }

        let drawable = update.drawable
        guard let cb = pipeline.queue.makeCommandBuffer() else { return }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        rp.colorAttachments[0].storeAction = .store
        let e = cb.makeRenderCommandEncoder(descriptor: rp)!
        if let item {
            e.setRenderPipelineState(renderPS)
            e.setFragmentTexture(item.tex.tex, index: 0)
            var p = DispP(sharp: s.sharpness, enable: s.sharpen ? 1 : 0, showMask: s.showMask ? 1 : 0, bright: s.brightness, contrast: s.contrast, sat: s.saturation, vib: s.vibrance, gamma: s.gamma)
            e.setFragmentBytes(&p, length: MemoryLayout<DispP>.stride, index: 0)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        e.endEncoding()
        if changed, let item, recorder.isRecording, let (pb, tex, ref) = recorder.target() {
            var rs = s; rs.showMask = false
            encodeDisplay(cb, tex, item, rs)
            let t = item.cap
            cb.addCompletedHandler { [weak self] _ in _ = ref; self?.recorder.appendVideo(pb, time: t) }
        }
        let keep = item
        cb.addCompletedHandler { _ in _ = keep }
        if changed, let item, !item.generated {
            let cap = item.cap
            drawable.addPresentedHandler { [weak self] d in
                guard let self, d.presentedTime > 0 else { return }
                let ms = (d.presentedTime - cap) * 1000
                if ms > 0 && ms < 1000 { self.stats.with { $0.glassMs = $0.glassMs * 0.95 + ms * 0.05 } }
            }
        }
        cb.present(drawable)
        cb.commit()
    }

    func updateStats(_ now: Double) {
        if now - lastStatT < 0.2 { return }
        let s = settings.get()
        var shown = 0, gen = 0, uniq = 0
        var st = (captured: 0, dups: 0, dropped: 0, late: 0, failed: 0, skipped: 0, ms: 0.0, signal: "")
        var raised = 0
        var enhMs = 0.0
        var glass = 0.0
        var lat = (cap: 0.0, proc: 0.0, total: 0.0)
        stats.with {
            enhMs = $0.enhanceMs
            glass = $0.glassMs
            lat = ($0.captureMs, $0.procMs, $0.latencyMs)
            shown = $0.shown; gen = $0.shownGen; uniq = $0.unique; raised = $0.raisedBlackCount
            st = ($0.captured, $0.dups, $0.dropped, $0.late, $0.genFailed, $0.skipped, $0.genMs, $0.signal)
        }
        let dt = now - lastStatT
        fpsOut = Double(shown - lastShown) / dt
        fpsGen = Double(gen - lastShownGen) / dt
        fpsIn = Double(uniq - lastUnique) / dt
        lastShown = shown; lastShownGen = gen; lastUnique = uniq; lastStatT = now

        var lines: [String] = []
        if s.showStats {
            var modeName = s.mode.name
            if (s.mode == .videoToolbox || s.mode == .hybrid) && !pipeline.vtAvailable { modeName += " (unavailable→3)" }
            if s.mode == .metalFX && !pipeline.mfxAvailable && pipeline.mfxTriedPublic { modeName += " (unavailable→3)" }
            lines += [
                String(format: " OUT %4.1f fps   (game %4.1f + generated %4.1f)", fpsOut, fpsIn, fpsGen),
                " Gen:    \(s.genEnabled ? "ON " : "OFF") \(modeName)\(s.mode == .metalFX ? (s.mfxUV ? " [mv:UV]" : " [mv:px]") : "")",
                String(format: " Gen time %4.1f ms   buffer %d frames", st.ms, pipeline.display.target),
                " Sharpen: \(s.sharpen ? String(format: "ON %.2f", s.sharpness) : "OFF")   Text protect: \(s.protect ? "ON" : "OFF")\(s.showMask ? "  [mask]" : "")",
                " Input:  \(st.signal)  via \(capture.deviceName)",
                " repeats \(pipeline.display.underflows)  drops \(pipeline.display.driftDrops)  capture-drops \(st.dropped)  gen-skipped \(st.skipped)  failed \(st.failed)",
                " 1/2/3/4 mode  G gen  S sharpen  [ ] amount  P protect  H mask",
                " -/= delay  M mv units  F hide  Q quit",
            ]
        }
        if Int(now * 2) % 10 == 0 { log(String(format: "stats: OUT %.1f game %.1f gen %.1f | gen %.1fms enh %d %.1fms | lat cap %.1f proc %.1f total %.1f PRESENTED %.1f target %.0f | under %d drops %d holds %d", fpsOut, fpsIn, fpsGen, st.ms, s.enhance, enhMs, lat.cap, lat.proc, lat.total, glass, pipeline.display.targetMs, pipeline.display.underflows, pipeline.display.driftDrops, pipeline.display.holds)) }
        webui?.emit("frame", value: [
            "live": fpsIn > 0.5, "w": FW, "h": FH, "preview_url": "",
            "status": fpsIn > 0.5 ? String(format: "%@ · %.0f fps", capture.deviceName, fpsOut) : "لا توجد صورة من \(capture.deviceName)",
        ] as [String: Any])
        if let pm = model {
            pm.outFps = fpsOut
            var modeName = s.mode.arabic
            if (s.mode == .videoToolbox || s.mode == .hybrid) && !pipeline.vtAvailable { modeName += " (غير متاح ← Flow)" }
            if s.mode == .metalFX && !pipeline.mfxAvailable && pipeline.mfxTriedPublic { modeName += " (غير متاح ← Flow)" }
            pm.stats = [
                StatRow(id: "الإخراج", value: String(format: "%.1f fps", fpsOut)),
                StatRow(id: "تأخير البرنامج", value: String(format: "%.0f ms (+ الكرت والشاشة)", glass)),
                StatRow(id: "هدف التأخير", value: String(format: "%.0f ms", pipeline.display.targetMs)),
                StatRow(id: "من اللعبة", value: String(format: "%.1f fps", fpsIn)),
                StatRow(id: "مولّدة", value: String(format: "%.1f fps", fpsGen)),
                StatRow(id: "الجنريتر", value: !s.genEnabled ? "مطفي" : (s.lowLatency ? "⚡ وضع السرعة (Flow توقّع)" : modeName)),
                StatRow(id: "وقت التوليد", value: String(format: "%.1f ms (من 33)", st.ms)),
                StatRow(id: "وقت التنعيم", value: s.enhance == 0 ? "—" : String(format: "%.1f ms", enhMs)),
                StatRow(id: "الإشارة", value: st.signal),
                StatRow(id: "الكرت", value: capture.deviceName),
                StatRow(id: "الصوت", value: capture.audioName),
                StatRow(id: "تكرار / حذف فريم", value: "\(pipeline.display.underflows) / \(pipeline.display.driftDrops)"),
                StatRow(id: "تخطي التوليد / فشل", value: "\(st.skipped) / \(st.failed)"),
            ]
            pm.warning = raised >= 3 ? "الألوان باهتة: في الـPS5 خلّ RGB Range على Full" : ""
            pm.message = now < messageUntil ? message : ""
        }
        if s.showStats && now < messageUntil { lines.append(" " + message) }
        textLayer.isHidden = lines.isEmpty
        if lines.isEmpty { if textLayer.superlayer != nil { textLayer.removeFromSuperlayer() } }
        else if textLayer.superlayer == nil { metalLayer.addSublayer(textLayer) }
        textLayer.string = lines.joined(separator: "\n")
        let h = CGFloat(lines.count) * 17 + 10
        CATransaction.begin(); CATransaction.setDisableActions(true)
        textLayer.frame = CGRect(x: 16, y: view.bounds.height - 16 - h, width: 520, height: h)
        CATransaction.commit()
    }

    /// Remote control for testing: write key characters into ~/Library/Logs/FrameLator/cmd
    let cmdURL = debugDir.appendingPathComponent("cmd")
    func pollCommands() {
        guard let s = try? String(contentsOf: cmdURL, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: cmdURL)
        for ch in s where !ch.isWhitespace { handle(String(ch).lowercased()) }
        log("cmd: \(s.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    func key(_ e: NSEvent) {
        guard let c = e.charactersIgnoringModifiers?.lowercased() else { return }
        if e.keyCode == 53 { if isFullscreen { toggleFullscreen() }; return }   // Esc: leave fullscreen
        handle(c)
    }

    func handle(_ c: String) {
        switch c {
        case "1": settings.update { $0.mode = .videoToolbox }; flash("Generator: Apple ML (VideoToolbox)")
        case "2": settings.update { $0.mode = .metalFX }; flash("Generator: MetalFX (experimental)")
        case "3": settings.update { $0.mode = .metalFlow }; flash("Generator: Metal optical flow")
        case "4": settings.update { $0.mode = .hybrid }; flash("Generator: Hybrid (sharp flow + Apple ML)")
        case "g": settings.update { $0.genEnabled.toggle() }; flash(settings.get().genEnabled ? "Frame generation ON" : "Frame generation OFF (original 30 fps)")
        case "s": settings.update { $0.sharpen.toggle() }
        case "[": settings.update { $0.sharpness = max(0, $0.sharpness - 0.05) }
        case "]": settings.update { $0.sharpness = min(1, $0.sharpness + 0.05) }
        case "p": settings.update { $0.protect.toggle() }
        case "h": settings.update { $0.showMask.toggle() }
        case "f": toggleFullscreen()
        case "m": settings.update { $0.muted.toggle() }
        case "i": settings.update { $0.showStats.toggle() }
        case "-": settings.update { $0.delay = max(1.0 / 60, $0.delay - 1.0 / 60) }
        case "=", "+": settings.update { $0.delay = min(10.0 / 60, $0.delay + 1.0 / 60) }
        case "l": if let l = metalLink { l.preferredFrameLatency = l.preferredFrameLatency > 1.5 ? 1 : 2; flash("frame latency \(l.preferredFrameLatency)") }
        case "x": setDirect(!directMode)
        case "v": metalLayer.displaySyncEnabled.toggle(); flash("vsync \(metalLayer.displaySyncEnabled)")
        case "k": settings.update { $0.lowLatency.toggle() }; flash(settings.get().lowLatency ? "وضع السرعة شغال" : "وضع الجودة")
        case "c": takeShot()
        case "r": toggleRecording()
        case "e": settings.update { $0.enhance = ($0.enhance + 1) % 3 }
        case "q": NSApp.terminate(nil)
        default: break
        }
        updateStats(CACurrentMediaTime())
    }

    func applicationDidBecomeActive(_ n: Notification) {
        if isFullscreen { NSApp.presentationOptions = [.autoHideMenuBar, .autoHideDock] }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
