# Third-party software

FrameLator's reading and translating (vendor/vit, Sources/FrameLator/ViTranslatorCore.swift) and part of
its page scripts (ui/app.js, common.js, snapshot.js, i18n) come from VI Translator Desktop,
https://github.com/vi-translator/vi-translator-desktop, under the GNU Affero General Public License
v3.0 (vendor/vit/LICENSE). Modified for FrameLator in December 2026:

- ui: new layout, styles, name and icon; the parts for Xbox, PS5 remote play, OBS, TVs and the virtual
  camera are switched off.
- vendor/vit: the name and colours of the home-network page (ui/live.html, ui/i18n, core/src/lan_page.rs),
  and only the core is built. The upstream desktop app (src-tauri, ps, third-party) is left out.
- vendor/vit/core: pages/gta6.js is removed (it holds the game's own text) and src/pagescript.rs no longer
  carries a built-in script: the signed one that VI Translator's server offers is downloaded instead.

FrameLator is not made or endorsed by the VI Translator project.

If FrameLator is given to other people, it must be under the same licence, with its source code.

Fonts in ui/fonts (Lalezar, Changa, Cairo, Tajawal, Noto Sans Arabic): SIL Open Font License, see
the *-OFL.txt files beside them.
