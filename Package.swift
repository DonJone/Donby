// swift-tools-version: 5.10
import PackageDescription
import Foundation

let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let env = ProcessInfo.processInfo.environment
let targetArch = env["DONBY_ARCH"] ?? ""
let hostArch: String = {
    #if arch(arm64)
    return "arm64"
    #elseif arch(x86_64)
    return "x86_64"
    #else
    return "arm64"
    #endif
}()
let effectiveArch = targetArch.isEmpty ? hostArch : targetArch
let kernelLibDir = "\(packageRoot)/build_kernel/\(effectiveArch)"
let homebrewPrefix: String = {
    if let explicit = env["DONBY_DEPS_PREFIX"] ?? env["HOMEBREW_PREFIX"],
       !explicit.isEmpty,
       FileManager.default.fileExists(atPath: explicit) {
        return explicit
    }
    if targetArch == "x86_64" && FileManager.default.fileExists(atPath: "/usr/local/include") {
        return "/usr/local"
    }
    return FileManager.default.fileExists(atPath: "/opt/homebrew") ? "/opt/homebrew" : "/usr/local"
}()
let isPureBuild = ProcessInfo.processInfo.environment["DONBY_PURE"] == "1"
let disableChristmasModule = ProcessInfo.processInfo.environment["DONBY_NO_CHRISTMAS"] == "1"
let disableMTVModule = ProcessInfo.processInfo.environment["DONBY_NO_MTV"] == "1"

var packageProducts: [Product] = [
    .library(name: "DonbyCore", targets: ["DonbyCore"]),
    .library(name: "DonbyNetwork", targets: ["DonbyNetwork"]),
    .library(name: "DonbyKernelC", targets: ["DonbyKernelC"]),
    .library(name: "DonbyMetalRenderer", targets: ["DonbyMetalRenderer"]),
    .executable(name: "Donby", targets: ["DonbyApp"])
]
if !isPureBuild {
    packageProducts.insert(.library(name: "DonbyUHDModule", targets: ["DonbyUHDModule"]), at: 2)
}
if !disableMTVModule {
    packageProducts.insert(.library(name: "DonbyMTVModule", targets: ["DonbyMTVModule"]), at: isPureBuild ? 2 : 3)
}

var appDependencies: [Target.Dependency] = ["DonbyCore", "DonbyNetwork", "DonbyKernelC", "DonbyMetalRenderer"]
var appExcludes: [String] = []
var pureSwiftSettings: [SwiftSetting] = isPureBuild ? [.define("DONBY_PURE_BUILD")] : []
var mtvSwiftSettings: [SwiftSetting] = disableMTVModule ? [.define("DONBY_NO_MTV_BUILD")] : [.define("DONBY_MTV_MODULE")]
var appSwiftSettings: [SwiftSetting] = pureSwiftSettings + mtvSwiftSettings
var testDependencies: [Target.Dependency] = ["DonbyCore", "DonbyNetwork", "DonbyMetalRenderer", "DonbyKernelC"]
if !isPureBuild {
    appDependencies.insert("DonbyUHDModule", at: 2)
    testDependencies.append("DonbyUHDModule")
} else {
    appExcludes.append("Modules/UHD")
}
if !disableMTVModule {
    appDependencies.insert("DonbyMTVModule", at: isPureBuild ? 2 : 3)
    testDependencies.append("DonbyMTVModule")
} else {
    appExcludes.append("Modules/MTV")
}
if disableChristmasModule {
    appExcludes.append("Modules/Christmas")
} else {
    appSwiftSettings.append(.define("DONBY_CHRISTMAS_MODULE"))
}

var packageTargets: [Target] = [
    .target(
        name: "DonbyCore",
        path: "Sources/DonbyCore",
        resources: [
            .copy("Resources/Localizations")
        ],
        linkerSettings: [
            .linkedFramework("Accelerate"),
            .linkedFramework("AVFAudio"),
            .linkedFramework("CoreAudio"),
            .linkedFramework("IOKit"),
            .linkedFramework("MediaPlayer"),
            .linkedFramework("Security")
        ]
    ),
    .target(
        name: "DonbyNetwork",
        dependencies: ["DonbyCore", "DonbyKernelC"],
        path: "Sources/DonbyNetwork",
        linkerSettings: [
            .linkedLibrary("z"),
            .linkedFramework("Network"),
            .linkedFramework("AVFoundation")
        ]
    ),
    .target(
        name: "DonbyKernelC",
        path: "Sources/DonbyKernelC",
        publicHeadersPath: "include",
        cSettings: [
            .unsafeFlags([
                "-O3",
                "-I\(homebrewPrefix)/include",
                "-I\(homebrewPrefix)/opt/ffmpeg/include",
                "-I\(homebrewPrefix)/opt/libass/include",
                "-I\(homebrewPrefix)/opt/libbluray/include",
                "-I\(homebrewPrefix)/opt/libudfread/include"
            ])
        ],
        linkerSettings: [
            .unsafeFlags([
                "-L\(kernelLibDir)",
                "-ldonby_kernel",
                "-L\(homebrewPrefix)/lib",
                "-L\(homebrewPrefix)/opt/ffmpeg/lib",
                "-L\(homebrewPrefix)/opt/libass/lib",
                "-L\(homebrewPrefix)/opt/libbluray/lib",
                "-L\(homebrewPrefix)/opt/libudfread/lib",
                "-lavformat",
                "-lavcodec",
                "-lavutil",
                "-lswresample",
                "-lswscale",
                "-lass",
                "-lbluray",
                "-ludfread"
            ]),
            .linkedFramework("CoreVideo"),
            .linkedFramework("CoreGraphics"),
            .linkedFramework("VideoToolbox"),
            .linkedFramework("AudioToolbox"),
            .linkedFramework("CoreFoundation")
        ]
    ),
    .target(
        name: "DonbyMetalRenderer",
        dependencies: ["DonbyKernelC"],
        path: "Sources/DonbyMetalRenderer",
        linkerSettings: [
            .linkedFramework("MetalFX"),
            .linkedFramework("MetalPerformanceShaders"),
            .linkedFramework("MetalPerformanceShadersGraph")
        ]
    ),
    .executableTarget(
        name: "DonbyApp",
        dependencies: appDependencies,
        path: "Sources/DonbyApp",
        exclude: appExcludes,
        swiftSettings: appSwiftSettings,
        linkerSettings: [
            .linkedFramework("AVKit"),
            .unsafeFlags(["-Xlinker", "-headerpad_max_install_names"])
        ]
    ),
    .testTarget(
        name: "DonbyCoreTests",
        dependencies: testDependencies,
        path: "Tests/DonbyCoreTests",
        swiftSettings: pureSwiftSettings + mtvSwiftSettings + [.unsafeFlags(["-Xfrontend", "-disable-target-os-checking"])]
    )
]

if !isPureBuild {
    // Optional, cleanly removable UHDNow service integration module.
    // Pass DONBY_PURE=1 (or delete Sources/DonbyUHDModule + Sources/DonbyApp/Modules/UHD)
    // to build a 100% standalone core Emby / Jellyfin / Local / IPTV Donby binary.
    packageTargets.insert(
        .target(
            name: "DonbyUHDModule",
            dependencies: ["DonbyCore", "DonbyNetwork"],
            path: "Sources/DonbyUHDModule"
        ),
        at: 2
    )
}

if !disableMTVModule {
    // Optional, cleanly removable MTV / Concert / Music extension module.
    // Pass DONBY_NO_MTV=1 (orthogonal to DONBY_PURE=1) to physically exclude
    // Sources/DonbyMTVModule and Sources/DonbyApp/Modules/MTV.
    packageTargets.insert(
        .target(
            name: "DonbyMTVModule",
            dependencies: ["DonbyCore", "DonbyNetwork"],
            path: "Sources/DonbyMTVModule"
        ),
        at: isPureBuild ? 2 : 3
    )
}

let package = Package(
    name: "Donby",
    platforms: [
        .macOS(.v13)
    ],
    products: packageProducts,
    targets: packageTargets
)
