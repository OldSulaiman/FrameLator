// FrameLator's shell around the translator: the live picture's place, frame generation, colours,
// the deck under the picture (frames, sound, recording) and the keys. Loaded after app.js.
(() => {
  const FG = window.__FG;

  // ---- the picture box is a hole: the live picture is drawn natively under the page there
  const gif = "data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7";
  const keepImg = () => { const f = $("frame"); if (f && !f.getAttribute("src")) f.src = gif; };
  keepImg();
  new MutationObserver(keepImg).observe($("frame"), { attributes: true, attributeFilter: ["src"] });

  let last = "";
  const report = () => {
    const r = $("frame").getBoundingClientRect();
    const shows = (el) => el && getComputedStyle(el).display !== "none";
    const visible = r.width > 2 && r.height > 2 && !shows($("preview-off")) && !shows($("empty"));
    const k = [r.x, r.y, r.width, r.height].map(Math.round).join(",") + visible;
    if (k !== last) { last = k; FG.call("fg_rect", { x: r.x, y: r.y, w: r.width, h: r.height, visible }); }
  };
  // (the picture is fitted again whenever its box changes: the log bar, a mode, the editing bar)
  new ResizeObserver(() => { fitFrame(); report(); }).observe($("viewport"));
  new ResizeObserver(report).observe($("frame"));
  window.addEventListener("resize", () => requestAnimationFrame(report));
  new MutationObserver(report).observe(document.documentElement, { attributes: true, subtree: true, attributeFilter: ["class", "style", "data-mode", "hidden"] });
  setInterval(report, 400);

  // ---- settings: every control with data-k is one of the app's settings
  let state = null;
  const show = (v) => (typeof v === "number" ? (Number.isInteger(v) ? String(v) : v.toFixed(2)) : v ?? "");
  // the app names its numbers in Arabic; in another interface language, in English
  const STAT_EN = { "الإخراج": "Output", "تأخير البرنامج": "App delay", "هدف التأخير": "Target delay", "من اللعبة": "From the game", "مولّدة": "Generated",
    "الجنريتر": "Generator", "وقت التوليد": "Generation time", "وقت التنعيم": "Smoothing time", "الإشارة": "Signal", "الكرت": "Card", "الصوت": "Sound",
    "تكرار / حذف فريم": "Repeated / dropped", "تخطي التوليد / فشل": "Skipped / failed" };

  function render() {
    if (!state) return;
    document.querySelectorAll("[data-k]").forEach((el) => {
      const v = state.s[el.dataset.k];
      if (el.type === "checkbox") el.checked = !!v;
      else if (document.activeElement !== el) el.value = String(v);
    });
    document.querySelectorAll("[data-v]").forEach((el) => { el.textContent = show(state.s[el.dataset.v]); });
    const ar = I18N.lang === "ar";
    $("fg-stats").innerHTML = (state.stats || []).map(([k, v]) => `<dt>${AS.esc(ar ? k : STAT_EN[k] || k)}</dt><dd><bdi>${AS.esc(v)}</bdi></dd>`).join("");
    renderDeck();
  }

  // One second of the picture: a tick per frame shown, the game's own and the generated ones between them.
  let stripKey = "";
  function renderStrip(real, gen) {
    const key = `${real}/${gen}`;
    if (key === stripKey) return;
    stripKey = key;
    const total = Math.min(real + gen, 60);
    const g = real + gen ? Math.round((gen * total) / (real + gen)) : 0;
    let html = "";
    for (let i = 0; i < 60; i++) {
      const made = i < total && Math.floor(((i + 1) * g) / total) > Math.floor((i * g) / total);
      html += `<i class="${i >= total ? "" : made ? "g" : "r"}"></i>`;
    }
    $("strip").innerHTML = html;
    $("n-real").textContent = real;
    $("n-gen").textContent = gen;
  }

  const SPEAKER = `<svg viewBox="0 0 24 24"><path d="M11 5 6 9H3v6h3l5 4V5Z"/>`;
  function renderDeck() {
    const fps = state.fps || 0;
    $("fg-fps").textContent = Math.round(fps);
    renderStrip(Math.max(0, Math.round(fps - (state.fpsGen || 0))), Math.round(state.fpsGen || 0));
    if (document.activeElement !== $("fg-vol")) $("fg-vol").value = state.s.volume;
    const muted = state.s.muted || state.s.volume === 0;
    $("fg-mute").innerHTML = SPEAKER + (muted ? `<path d="m22 9-6 6M16 9l6 6"/></svg>` : `<path d="M15.5 8.5a5 5 0 0 1 0 7M19 5a10 10 0 0 1 0 14"/></svg>`);
    $("fg-mute").classList.toggle("on", muted);
    const out = $("fg-out"), want = JSON.stringify(state.outputs) + I18N.lang;
    if (out.dataset.list !== want) {
      out.dataset.list = want;
      out.innerHTML = "";
      out.add(new Option(t("Default output"), ""));
      for (const [id, n] of state.outputs) out.add(new Option(n, id));
    }
    if (document.activeElement !== out) out.value = state.s.audioOut;
    const rec = state.rec ?? -1;
    $("fg-rec").classList.toggle("recording", rec >= 0);
    $("fg-rec-time").textContent = rec >= 0 ? `${Math.floor(rec / 60)}:${String(rec % 60).padStart(2, "0")}` : "";
    $("deck-warning").hidden = !state.warning;
    $("deck-warning").textContent = state.warning || "";
  }

  const set = async (patch) => { state = await FG.call("fg_set", { patch }); render(); };
  document.addEventListener("input", (e) => {
    const el = e.target, k = el.dataset?.k;
    if (!k) return;
    set({ [k]: el.type === "checkbox" ? el.checked : +el.value });
  });
  $("fg-reset-colour").addEventListener("click", () => set({ brightness: 0, contrast: 1, saturation: 1, vibrance: 0, gamma: 1 }));
  $("fg-vol").addEventListener("input", (e) => set({ volume: +e.target.value, muted: false }));
  $("fg-mute").addEventListener("click", () => state && set({ muted: !state.s.muted }));
  $("fg-out").addEventListener("change", (e) => set({ audioOut: e.target.value }));
  $("fg-fs").addEventListener("click", () => setFullscreen(!isFullscreen()));
  $("fg-shot").addEventListener("click", () => FG.call("fg_key", { key: "c" }));
  $("fg-rec").addEventListener("click", () => FG.call("fg_key", { key: "r" }).then(poll));
  async function poll() { try { state = await FG.call("fg_get"); render(); } catch {} }
  poll(); setInterval(poll, 1000);

  // ---- full screen always shows the game: Watch for it, and back to the mode before
  const pageFullscreen = setFullscreen;
  let modeBefore = null;
  window.setFullscreen = async (on) => {
    if (on && document.body.dataset.mode !== "play") { modeBefore = document.body.dataset.mode; setMode("play"); }
    await pageFullscreen(on);
    if (!on && modeBefore) { setMode(modeBefore); modeBefore = null; }
    requestAnimationFrame(report);
  };
  $("viewport").addEventListener("dblclick", () => {
    if (document.body.dataset.mode !== "play" && !editingAreas()) window.setFullscreen(true);
  });

  // ---- keys (not while typing)
  document.addEventListener("keydown", (e) => {
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    const el = e.target;
    if (el && (el.tagName === "INPUT" && !["checkbox", "range", "radio"].includes(el.type) || ["TEXTAREA", "SELECT"].includes(el.tagName) || el.isContentEditable)) return;
    const k = e.key.toLowerCase();
    if (k === "f") { window.setFullscreen(!isFullscreen()); e.preventDefault(); return; }
    if (["g", "k", "1", "2", "3", "4", "h", "p", "s", "m", "[", "]", "e", "c", "r"].includes(k)) { FG.call("fg_key", { key: k }).then(poll); e.preventDefault(); }
  });

  openTab("framegen");
})();
