#!/bin/zsh
# Builds FrameLator.app (no Xcode needed – Command Line Tools only)
set -e
cd "$(dirname "$0")"
# the phone page is compiled into the translation core: rebuild it when Rust is here
[ -f "$HOME/.cargo/env" ] && source "$HOME/.cargo/env"
LIB=vendor/vit/target/release/libvi_translator_ffi.a
if command -v cargo >/dev/null; then
  (cd vendor/vit && cargo build -p vi-translator-ffi --features offline --release) || [ -f $LIB ] || exit 1
elif [ ! -f $LIB ]; then
  echo "Rust is needed to build the translation core: https://rustup.rs" >&2
  exit 1
fi
swift build -c release
APP=FrameLator.app
rm -rf $APP
mkdir -p $APP/Contents/MacOS
cp .build/release/FrameLator $APP/Contents/MacOS/FrameLator
mkdir -p $APP/Contents/Resources
cp -R ui $APP/Contents/Resources/ui
cp Resources/AppIcon.icns $APP/Contents/Resources/AppIcon.icns
cp THIRD_PARTY.md vendor/vit/LICENSE $APP/Contents/Resources/
cp Resources/langs.json $APP/Contents/Resources/langs.json
cat > $APP/Contents/Info.plist <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.framelator</string>
  <key>CFBundleName</key><string>FrameLator</string>
  <key>CFBundleExecutable</key><string>FrameLator</string>
  <key>CFBundleDisplayName</key><string>FrameLator</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>2.0</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppSleepDisabled</key><true/>
  <key>NSCameraUsageDescription</key><string>FrameLator reads the PS5 picture from the capture card.</string>
  <key>NSMicrophoneUsageDescription</key><string>FrameLator plays the PS5 sound from the capture card.</string>
</dict>
</plist>
EOF
# the translation core goes inside the app, so it opens on any Mac
BIN=$APP/Contents/MacOS/FrameLator
CORE=$(otool -L $BIN | awk '/libvi_translator_ffi/{print $1}')
if [ -n "$CORE" ]; then
  mkdir -p $APP/Contents/Frameworks
  cp vendor/vit/target/release/libvi_translator_ffi.dylib $APP/Contents/Frameworks/
  install_name_tool -id @rpath/libvi_translator_ffi.dylib $APP/Contents/Frameworks/libvi_translator_ffi.dylib
  install_name_tool -change "$CORE" @executable_path/../Frameworks/libvi_translator_ffi.dylib $BIN
  codesign --force --sign - $APP/Contents/Frameworks/libvi_translator_ffi.dylib
fi
codesign --force --sign - $APP
echo "Built $(pwd)/$APP"
touch $APP
