import SwiftUI
import AppKit

struct StatRow: Identifiable { let id: String; let value: String }

final class PanelModel: ObservableObject {
    let settings: Settings
    @Published var s: SettingsSnapshot
    @Published var stats: [StatRow] = []
    @Published var outFps: Double = 0
    @Published var warning = ""
    @Published var message = ""
    var onQuit: (() -> Void)?
    var onFullscreen: (() -> Void)?
    var onToggleSidebar: (() -> Void)?
    @Published var isFullscreen = false
    @Published var videoDevs: [DeviceInfo] = []
    @Published var audioInDevs: [DeviceInfo] = []
    @Published var audioOutDevs: [DeviceInfo] = []

    func refreshDevices() {
        DispatchQueue.global(qos: .userInitiated).async {
            let v = Devices.video(), ai = Devices.audioIn(), ao = Devices.audioOut()
            DispatchQueue.main.async { self.videoDevs = v; self.audioInDevs = ai; self.audioOutDevs = ao }
        }
    }

    init(settings: Settings) {
        self.settings = settings
        s = settings.get()
    }
    func refresh() { let n = settings.get(); if n != s { s = n } }
    func b<T>(_ kp: WritableKeyPath<SettingsSnapshot, T>) -> Binding<T> {
        Binding(get: { self.s[keyPath: kp] },
                set: { v in self.settings.update { $0[keyPath: kp] = v }; self.s = self.settings.get() })
    }
    var bufferFrames: Binding<Int> {
        Binding(get: { Int((self.s.delay * 60).rounded()) },
                set: { v in self.settings.update { $0.delay = Double(v) / 60 }; self.s = self.settings.get() })
    }
    func resetColour() {
        settings.update { $0.brightness = 0; $0.contrast = 1; $0.saturation = 1; $0.vibrance = 0; $0.gamma = 1 }
        s = settings.get()
    }
}

extension GenMode {
    var arabic: String {
        switch self {
        case .hybrid: return "هجين"
        case .videoToolbox: return "Apple ML"
        case .metalFlow: return "Flow"
        case .metalFX: return "MetalFX"
        }
    }
}

struct SliderRow: View {
    let title: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    let neutral: Float
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: "%.2f", value)).monospacedDigit().foregroundStyle(.secondary)
                Button { value = neutral } label: { Image(systemName: "arrow.counterclockwise") }
                    .buttonStyle(.borderless).help("إرجاع")
                    .opacity(abs(value - neutral) > 0.001 ? 1 : 0.25)
            }
            Slider(value: $value, in: range)
        }
    }
}

struct SidebarView: View {
    @ObservedObject var m: PanelModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    Text("FrameLator").font(.title2.bold())
                    Spacer()
                    Text(String(format: "%.0f", m.outFps)).font(.system(size: 34, weight: .bold)).monospacedDigit()
                        .foregroundStyle(m.outFps > 57 ? .green : (m.outFps > 40 ? .orange : .red))
                    Text("fps").foregroundStyle(.secondary)
                }
                if !m.warning.isEmpty {
                    Label(m.warning, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).font(.callout)
                }

                GroupBox("توليد الفريمات") {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("تشغيل التوليد (30 ← 60)", isOn: m.b(\.genEnabled))
                        Toggle("⚡ وضع السرعة: أقل تأخير، جودة أقل", isOn: m.b(\.lowLatency))
                        if m.s.lowLatency {
                            Text("يعرض الفريم الحقيقي فوراً ويتوقع اللي بعده. الجنريتر المستخدم: Flow فقط").font(.footnote).foregroundStyle(.secondary)
                        }
                        Picker("الجنريتر", selection: m.b(\.mode)) {
                            ForEach([GenMode.hybrid, .videoToolbox, .metalFlow, .metalFX], id: \.self) { Text($0.arabic).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        Toggle("حماية الكلام والخريطة", isOn: m.b(\.protect))
                        Toggle("لوّن المناطق المحمية", isOn: m.b(\.showMask))
                        Stepper(value: m.bufferFrames, in: 1...6) {
                            Text(m.bufferFrames.wrappedValue <= 1 ? "هامش الأمان: بدون (أقل تأخير)" : "هامش الأمان: +\(Int(Double(m.bufferFrames.wrappedValue - 1) * 16.7)) ms (زِده لو شفت تقطيع)")
                        }
                    }.padding(6)
                }

                GroupBox("تنعيم الصورة (شكل 4K)") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("", selection: m.b(\.enhance)) {
                            Text("بدون").tag(0)
                            Text("FXAA").tag(1)
                            Text("Supersample 4K").tag(2)
                        }
                        .pickerStyle(.segmented)
                        Text(m.s.enhance == 0 ? "الصورة كما هي من اللعبة" :
                             m.s.enhance == 1 ? "ينعّم الحواف المسننة فقط، خفيف جداً" :
                             "⚠️ يكبّر لـ4K ثم يصغّر: ثقيل على M1 (~12ms) ويسبب تقطيع مع التوليد")
                            .font(.footnote).foregroundStyle(.secondary)
                    }.padding(6)
                }

                GroupBox("الحدة") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("تحديد الصورة (CAS)", isOn: m.b(\.sharpen))
                        SliderRow(title: "القوة", value: m.b(\.sharpness), range: 0...1, neutral: 0.35)
                            .disabled(!m.s.sharpen)
                    }.padding(6)
                }

                GroupBox("الألوان") {
                    VStack(alignment: .leading, spacing: 8) {
                        SliderRow(title: "السطوع", value: m.b(\.brightness), range: -0.2...0.2, neutral: 0)
                        SliderRow(title: "التباين", value: m.b(\.contrast), range: 0.7...1.4, neutral: 1)
                        SliderRow(title: "التشبع", value: m.b(\.saturation), range: 0...2, neutral: 1)
                        SliderRow(title: "الحيوية (Vibrance)", value: m.b(\.vibrance), range: 0...1, neutral: 0)
                        SliderRow(title: "الجاما (تفتيح الظلال)", value: m.b(\.gamma), range: 0.7...1.4, neutral: 1)
                        Button("إرجاع الألوان الأصلية") { m.resetColour() }
                    }.padding(6)
                }

                GroupBox("المصادر") {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("الصورة", selection: m.b(\.videoDevice)) {
                            Text("تلقائي (كرت الكابتشر)").tag("")
                            ForEach(m.videoDevs) { Text($0.name).tag($0.id) }
                        }
                        Picker("مدخل الصوت", selection: m.b(\.audioDevice)) {
                            Text("تلقائي (صوت الكرت)").tag("")
                            Text("بدون صوت").tag("none")
                            ForEach(m.audioInDevs) { Text($0.name).tag($0.id) }
                        }
                        Button("تحديث القائمة") { m.refreshDevices() }
                        Text("البرنامج يحتاج صورة 1920×1080.").font(.footnote).foregroundStyle(.secondary)
                    }.padding(6)
                }

                GroupBox("الإحصائيات") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(m.stats) { r in
                            HStack {
                                Text(r.id).foregroundStyle(.secondary)
                                Spacer()
                                Text(r.value).monospacedDigit()
                            }.font(.callout)
                        }
                        Toggle("اعرضها على شاشة اللعب", isOn: m.b(\.showStats)).padding(.top, 6)
                    }.padding(6)
                }

                if !m.message.isEmpty {
                    Text(m.message).font(.footnote).foregroundStyle(.secondary)
                }
                HStack {
                    Text("الأزرار: F ملء الشاشة · Esc خروج منه · G التوليد · K السرعة · ⌘, الإعدادات · ⌘Q خروج").font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    Button("إغلاق") { m.onQuit?() }
                }
            }
            .padding(18)
        }
        .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial)
        .environment(\.layoutDirection, .rightToLeft)
    }
}

/// Bottom bar under the picture, like a video player.
struct ControlBar: View {
    @ObservedObject var m: PanelModel
    var body: some View {
        HStack(spacing: 14) {
            Button { m.onToggleSidebar?() } label: { Image(systemName: "sidebar.left") }
                .help("إظهار / إخفاء الإعدادات")
            Text(String(format: "%.0f fps", m.outFps)).monospacedDigit().font(.callout.bold())
                .foregroundStyle(m.outFps > 57 ? .green : (m.outFps > 40 ? .orange : .red))
                .frame(width: 60, alignment: .leading)
            Toggle("توليد", isOn: m.b(\.genEnabled)).toggleStyle(.switch).controlSize(.small)
            Toggle("⚡ سرعة", isOn: m.b(\.lowLatency)).toggleStyle(.switch).controlSize(.small)
            Spacer()
            Button { m.settings.update { $0.muted.toggle() }; m.refresh() } label: {
                Image(systemName: m.s.muted || m.s.volume == 0 ? "speaker.slash.fill" : (m.s.volume < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.3.fill"))
                    .frame(width: 20)
            }.help("كتم")
            Slider(value: m.b(\.volume), in: 0...1).frame(width: 140)
            Menu {
                Picker("مخرج الصوت", selection: m.b(\.audioOut)) {
                    Text("الافتراضي (حق النظام)").tag("")
                    ForEach(m.audioOutDevs) { Text($0.name).tag($0.id) }
                }.pickerStyle(.inline)
            } label: { Image(systemName: "hifispeaker") }
                .menuStyle(.borderlessButton).fixedSize().help("مخرج الصوت")
            Button { m.onFullscreen?() } label: {
                Image(systemName: m.isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }.help("ملء الشاشة (F)")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.bar)
    }
}
