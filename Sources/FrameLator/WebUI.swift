import AppKit
import WebKit
import CoreText

/// FrameLator's interface (the ui/ folder) as the main window.
/// Its Tauri calls (`invoke`, `listen`, the window's full screen) are answered here, by the app and
/// the translation core; the live game picture is the app's Metal view under the page's preview box.
final class WebUI: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    let web: WKWebView
    let vit: TranslationHost
    unowned let app: AppDelegate
    private let work = DispatchQueue(label: "webui-calls", qos: .userInitiated, attributes: .concurrent)
    private var lastTarget = ""
    private var loaded = false

    static var uiDir: URL {
        if let r = Bundle.main.resourceURL?.appendingPathComponent("ui"), FileManager.default.fileExists(atPath: r.path) { return r }
        return URL(fileURLWithPath: "ui")   // `swift run` in the project folder
    }
    static var resource: URL {
        if let r = Bundle.main.resourceURL, FileManager.default.fileExists(atPath: r.appendingPathComponent("langs.json").path) { return r }
        return URL(fileURLWithPath: "Resources")
    }

    init(app: AppDelegate, vit: TranslationHost) {
        self.app = app
        self.vit = vit
        let conf = WKWebViewConfiguration()
        let ucc = WKUserContentController()
        conf.userContentController = ucc
        conf.preferences.setValue(true, forKey: "developerExtrasEnabled")
        web = WKWebView(frame: .zero, configuration: conf)
        super.init()
        ucc.addScriptMessageHandler(self, contentWorld: .page, name: "fg")
        ucc.addUserScript(WKUserScript(source: WebUI.shimJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web.setValue(false, forKey: "drawsBackground")      // the game picture shows through the preview box
        web.underPageBackgroundColor = .clear
        web.navigationDelegate = self
        if #available(macOS 13.3, *) { web.isInspectable = true }
        WebUI.registerBundledFonts()
        let dir = WebUI.uiDir
        web.loadFileURL(dir.appendingPathComponent("index.html"), allowingReadAccessTo: dir)
        lastTarget = (vit.configObject()["target_lang"] as? String) ?? ""
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true }

    // ---------------------------------------------------------------- events to the page

    /// `json` is the payload as JSON text.
    func emit(_ name: String, json: String) {
        let n = (try? String(data: JSONSerialization.data(withJSONObject: [name]), encoding: .utf8)).flatMap { $0 }.map { String($0.dropFirst().dropLast()) } ?? "\"\(name)\""
        let js = "window.__FG && window.__FG.emit(\(n), \(json));"
        DispatchQueue.main.async { if self.loaded { self.web.evaluateJavaScript(js, completionHandler: nil) } }
    }
    func emit(_ name: String, value: Any) {
        guard let d = try? JSONSerialization.data(withJSONObject: [value], options: [.fragmentsAllowed]), let s = String(data: d, encoding: .utf8) else { return }
        emit(name, json: String(s.dropFirst().dropLast()))
    }

    // ---------------------------------------------------------------- calls from the page

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any], let cmd = body["cmd"] as? String else { replyHandler(nil, "bad call"); return }
        let args = body["args"] as? [String: Any] ?? [:]
        if cmd == "fg_log" { log("page: \(args["msg"] ?? "")"); replyHandler(nil, nil); return }
        if !["fg_rect", "fg_get", "sound_status", "lan_info", "list_tvs", "perf_status", "memory_status"].contains(cmd) { log("page call: \(cmd)") }
        // UI-side calls stay on the main thread; the rest may block (network, files, the core)
        if WebUI.mainCalls.contains(cmd) {
            do { replyHandler(WebUI.clean(try handle(cmd, args)), nil) } catch { replyHandler(nil, WebUI.text(error)) }
            return
        }
        work.async {
            let r: Result<Any?, Error> = Result { try self.handle(cmd, args) }
            DispatchQueue.main.async {
                switch r {
                case .success(let v): replyHandler(WebUI.clean(v), nil)
                case .failure(let e): replyHandler(nil, WebUI.text(e))
                }
            }
        }
    }

    static let mainCalls: Set<String> = ["__fullscreen", "fg_rect", "fg_key", "fg_get", "fg_set", "back_to_game",
                                         "open_snapshots_folder", "open_previews_folder", "open_frames_folder", "open_lan_page"]

    struct Fail: LocalizedError { let msg: String; var errorDescription: String? { msg } }
    static func text(_ e: Error) -> String { (e as? LocalizedError)?.errorDescription ?? "\(e)" }
    static func json(_ s: String) -> Any? { (try? JSONSerialization.jsonObject(with: Data(s.utf8), options: [.fragmentsAllowed])) }
    /// JSON nulls are fine for WebKit; `nil` becomes `undefined`.
    static func clean(_ v: Any?) -> Any? { v is NSNull ? nil : v }
    static let notHere = "غير متاح في FrameLator على الماك"

    private func handle(_ cmd: String, _ a: [String: Any]) throws -> Any? {
        let e = vit.engine
        switch cmd {
        // --- settings
        case "get_config":
            return vit.configObject()
        case "save_config":
            guard let cfg = a["config"] as? [String: Any] else { throw Fail(msg: "no config") }
            let data = try JSONSerialization.data(withJSONObject: cfg)
            try e.updateConfig(patch: String(decoding: data, as: UTF8.self))
            if let t = cfg["target_lang"] as? String, t != lastTarget, !t.isEmpty {
                lastTarget = t
                try? e.setTargetLang(code: t)
            }
            DispatchQueue.main.async { self.app.applyTranslatorConfig(cfg) }
            return nil
        case "list_langs":
            let d = try Data(contentsOf: WebUI.resource.appendingPathComponent("langs.json"))
            return (WebUI.json(String(decoding: d, as: UTF8.self)) as? [String: Any])?["langs"]
        case "list_fonts":
            return WebUI.fonts()
        case "has_offline": return true
        case "app_version": return "2.0"
        case "dev_build": return false
        case "dev_report", "set_snap_hotkey", "back_to_game", "fg_log": return nil
        case "update_status": return nil
        case "install_update": throw Fail(msg: "التحديث التلقائي " + WebUI.notHere)
        case "page_options": return WebUI.json(e.pageOptions(game: a["game"] as? String ?? e.game()))
        case "get_screen": return WebUI.json(e.screenJson())
        case "perf_status": return WebUI.json(e.perfJson())

        // --- translation memory
        case "memory_status": return WebUI.json(e.memoryStatsJson())
        case "memory_clear": e.memoryClear(); return nil
        case "memory_line", "memory_probe", "get_phone": return nil

        // --- the picture source: FrameLator's capture devices
        case "list_sources":
            return ["windows": [Any](), "devices": Devices.video().map(\.name),
                    "obs": ["ok": false, "error": "OBS " + WebUI.notHere],
                    "screens": [Any](), "xbox": NSNull(), "ps5": NSNull()] as [String: Any]
        case "list_windows", "list_screens": return [Any]()
        case "window_still", "find_picture": throw Fail(msg: "قراءة النوافذ " + WebUI.notHere + ": اختر كرت الكابتشر")
        case "sound_inputs":
            return ["inputs": Devices.audioIn().map(\.name), "status": ""] as [String: Any]
        case "sound_status":
            let n = app.capture.audioName
            return n == "—" || n.isEmpty ? "none" : (n == "بدون صوت" ? "none" : "playing|\(n)")
        case "vcam_status": return "الكاميرا الافتراضية " + WebUI.notHere
        case "frame_saver_status": return ["on": false, "saved": 0, "folder": ""] as [String: Any]
        case "save_preview", "open_xbox": throw Fail(msg: WebUI.notHere)

        // --- snapshots
        case "take_snapshot":
            return WebUI.json(try vit.snapshot())
        case "save_snapshot_render":
            let id = a["id"] as? String ?? "snapshot", lang = a["lang"] as? String ?? ""
            guard let s = a["data"] as? String, let comma = s.firstIndex(of: ","), let png = Data(base64Encoded: String(s[s.index(after: comma)...])) else { throw Fail(msg: "no picture") }
            let dir = WebUI.picturesDir("Snapshots")
            let url = dir.appendingPathComponent("\(id)\(lang.isEmpty ? "" : "-" + lang).png")
            try png.write(to: url)
            return url.path
        case "open_snapshots_folder": let d = WebUI.picturesDir("Snapshots"); NSWorkspace.shared.open(d); return d.path
        case "open_previews_folder": let d = WebUI.picturesDir("Previews"); NSWorkspace.shared.open(d); return d.path
        case "open_frames_folder": let d = WebUI.picturesDir("Frames"); NSWorkspace.shared.open(d); return d.path

        // --- the home network page and TVs
        case "lan_info": return WebUI.json(e.lanInfo())
        case "open_lan_page":
            if let info = WebUI.json(e.lanInfo()) as? [String: Any], let u = info["url"] as? String, let url = URL(string: u) { NSWorkspace.shared.open(url) }
            return nil
        case "find_tvs":
            _ = try? e.startTvServer(port: 8791)
            return e.findTvs().map { ["address": $0.address, "id": $0.id, "name": $0.name, "connected": $0.connected] as [String: Any] }
        case "connect_tv":
            _ = try? e.startTvServer(port: 8791)
            return try e.pairTv(address: a["address"] as? String ?? "", code: a["code"] as? String ?? "", deviceName: Host.current().localizedName ?? "Mac")
        case "list_tvs":
            return e.listTvs().map { ["id": $0.id, "name": $0.name, "online": $0.online] as [String: Any] }
        case "remove_tv":
            _ = e.removeTv(id: a["id"] as? String ?? ""); return nil

        // --- FrameLator itself
        case "__fullscreen":
            app.setFullscreen((a["on"] as? Bool) ?? false); return nil
        case "fg_rect":
            app.placeGame(x: a["x"] as? Double ?? 0, y: a["y"] as? Double ?? 0, w: a["w"] as? Double ?? 0, h: a["h"] as? Double ?? 0,
                          visible: a["visible"] as? Bool ?? false)
            return nil
        case "fg_key":
            app.handle((a["key"] as? String ?? "").lowercased()); return nil
        case "fg_get":
            return app.fgState()
        case "fg_set":
            if let patch = a["patch"] as? [String: Any] { app.applyFG(patch) }
            return app.fgState()

        default:
            if cmd.hasPrefix("ps5_") { throw Fail(msg: "تشغيل الـPS5 عن بعد " + WebUI.notHere + ": استخدم كرت الكابتشر") }
            log("webui: unknown call \(cmd)")
            throw Fail(msg: "\(cmd): " + WebUI.notHere)
        }
    }

    static func picturesDir(_ sub: String) -> URL {
        let d = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0].appendingPathComponent("FrameLator/\(sub)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// The page's bundled fonts, also usable by name everywhere in this app.
    static func registerBundledFonts() {
        let dir = uiDir.appendingPathComponent("fonts")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for f in files where f.pathExtension.lowercased() == "ttf" {
            CTFontManagerRegisterFontsForURL(f as CFURL, .process, nil)
        }
    }

    /// Font families with the languages whose letters they have (as the desktop's list_fonts).
    static func fonts() -> [[String: Any]] {
        var needs: [String: [Int]] = [:]
        if let d = try? Data(contentsOf: resource.appendingPathComponent("langs.json")),
           let o = json(String(decoding: d, as: UTF8.self)) as? [String: Any], let n = o["needs"] as? [String: [Int]] { needs = n }
        var out: [[String: Any]] = []
        for fam in NSFontManager.shared.availableFontFamilies where !fam.hasPrefix(".") {
            guard let font = NSFont(name: fam, size: 12) ?? NSFontManager.shared.font(withFamily: fam, traits: [], weight: 5, size: 12) else { continue }
            let set = font.coveredCharacterSet
            let covers = needs.filter { _, cs in cs.allSatisfy { c in UnicodeScalar(c).map { set.contains($0) } ?? false } }.map(\.key).sorted()
            out.append(["name": fam, "covers": covers])
        }
        return out.sorted { ($0["name"] as! String).lowercased() < ($1["name"] as! String).lowercased() }
    }

    // ---------------------------------------------------------------- scripts

    /// Tauri's JS API, answered by FrameLator.
    static let shimJS = #"""
    (() => {
      const FG = window.__FG = { listeners: {} };
      window.addEventListener("error", (e) => window.webkit.messageHandlers.fg.postMessage({ cmd: "fg_log", args: { msg: `JS error: ${e.message} @ ${e.filename}:${e.lineno}` } }));
      window.addEventListener("unhandledrejection", (e) => window.webkit.messageHandlers.fg.postMessage({ cmd: "fg_log", args: { msg: `JS rejection: ${e.reason}` } }));
      const call = (cmd, args) => window.webkit.messageHandlers.fg.postMessage({ cmd, args: args || {} });
      FG.call = call;
      FG.emit = (name, payload) => {
        for (const cb of (FG.listeners[name] || []).slice()) { try { cb({ event: name, payload }); } catch (e) { console.error(e); } }
      };
      window.__TAURI__ = {
        core: { invoke: (cmd, args) => call(cmd, args) },
        event: {
          listen: (name, cb) => {
            (FG.listeners[name] ||= []).push(cb);
            return Promise.resolve(() => { FG.listeners[name] = (FG.listeners[name] || []).filter((f) => f !== cb); });
          },
        },
        window: { getCurrentWindow: () => ({ setFullscreen: (on) => call("__fullscreen", { on }) }) },
      };
    })();
    """#
}
