<p align="center"><img src="docs/icon.png" width="128" alt="FrameLator icon"></p>
<h1 align="center">FrameLator</h1>
<p align="center">A Mac app for playing a console through a capture card: it turns 30 fps games into 60 and translates their text live.</p>
<p align="center"><a href="README.ar.md">العربية</a></p>

![The FrameLator window, with a sample picture and sample translations](docs/screenshot-en.png)

> **What it is built on.** The translation is based on the open-source [VI Translator Desktop](https://github.com/vi-translator/vi-translator-desktop). Frame generation, picture processing, capture, recording and the new interface design are this project's own work.

## What it does

- **Frame generation.** Makes a frame between every two, with Metal optical flow, Apple's low-latency frame interpolation, or a hybrid of both.
- **Live translation.** Reads the game's text from the picture with Apple Vision and draws the translation over it, or lists it beside it. There is a free offline translator, and DeepL, Azure, Google, LibreTranslate, Claude and ChatGPT with your own key.
- **Picture controls.** Sharpening, edge smoothing, brightness, contrast, saturation, vibrance and gamma.
- **Recording and pictures.** Saves 60 fps video with the card's sound, and pictures with the translations on them.
- **On your phone.** Shows the live translations on another device on your home network. Off by default.

The app downloads reviewed translations and game pages from the VI Translator project's server. The text of those pages is not bundled here.

It works on the picture only. It never touches the console or the game.

## What you need

- A Mac with Apple silicon and macOS 26 or newer. Made and tuned on a MacBook Air M1.
- A capture card that gives 1920 × 1080 at 60 fps. Developed with a Mirabox card and a PS5.
- To build it yourself: Xcode Command Line Tools (`xcode-select --install`), [Rust](https://rustup.rs) and CMake.

## Download

Get `FrameLator.zip` from [Releases](https://github.com/OldSulaiman/FrameLator/releases/latest), unzip it and move FrameLator to Applications. The app is not notarized by Apple, so macOS stops it the first time: open System Settings, Privacy & Security, scroll down and click **Open Anyway**.

## Build

```sh
git clone <this repository's address> FrameLator
cd FrameLator
./build.sh
open FrameLator.app
```

The first build downloads and compiles the translation core's dependencies, so it takes a while. macOS asks for the camera and the microphone: that is how it gives an app the capture card's picture and sound.

## PS5 settings

| Setting | Value |
|---|---|
| Resolution | 1080p |
| HDR | Off |
| HDCP | Off |
| RGB Range | Full |

## Delay

Approximate delay from the picture reaching the Mac to it being shown, on a MacBook Air M1. The card's and the screen's own delay come on top.

| Mode | Delay |
|---|---|
| Quality (hybrid) | 130–160 ms |
| Speed mode | 100 ms |
| Generation off | 75 ms |

## Keys

| Key | Does |
|---|---|
| F | Full screen (Esc leaves it) |
| G | Frame generation on or off |
| K | Speed mode |
| 1 2 3 4 | Generator: Apple ML, MetalFX, Metal Flow, hybrid |
| S, [ ] | Sharpening on or off, less or more |
| P, H | Protect text and the map, show the protected parts |
| M | Mute |
| C, R | Save the picture, record video |

## The code

| Path | What is there |
|---|---|
| `Sources/FrameLator` | The app: capture, Metal pipeline, recording, window |
| `ui` | The interface (HTML, CSS, JavaScript) in a web view |
| `vendor/vit` | The translation core (Rust) |

The log is in `~/Library/Logs/FrameLator`.

## Licence and credits

[GNU AGPL v3.0](LICENSE). The translation core and part of the page scripts come from [VI Translator Desktop](https://github.com/vi-translator/vi-translator-desktop), changed for FrameLator. Details in [THIRD_PARTY.md](THIRD_PARTY.md).

FrameLator is an unofficial project. It is not affiliated with or endorsed by VI Translator, Sony, Rockstar Games or Take-Two Interactive.
