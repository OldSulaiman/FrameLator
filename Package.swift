// swift-tools-version:6.0
import PackageDescription

// The translation core (Rust, built in vendor/vit with `cargo build -p vi-translator-ffi --features offline --release`)
let vitLib = "\(Context.packageDirectory)/vendor/vit/target/release"

let package = Package(
    name: "FrameLator",
    platforms: [.macOS("26.0")],
    targets: [
        // the C header of the core's UniFFI layer
        .target(name: "vi_translator_ffiFFI", path: "Sources/vi_translator_ffiFFI"),
        .executableTarget(
            name: "FrameLator",
            dependencies: ["vi_translator_ffiFFI"],
            path: "Sources/FrameLator",
            linkerSettings: [
                .unsafeFlags(["-L\(vitLib)", "-lvi_translator_ffi"]),
                .linkedLibrary("c++"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Foundation"),
                .linkedFramework("CoreML"),
                .linkedFramework("Accelerate"),
                .linkedFramework("WebKit"),
                .linkedFramework("Vision"),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
