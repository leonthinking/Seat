// swift-tools-version: 5.9
import PackageDescription
import Foundation

let brewPrefix = ProcessInfo.processInfo.environment["HOMEBREW_PREFIX"] ?? "/opt/homebrew"
let decoderPrefix = ProcessInfo.processInfo.environment["SEATSIX_DECODER_PREFIX"]
let mpvPrefix = decoderPrefix ?? (brewPrefix + "/opt/mpv")
let systemPlayer = ProcessInfo.processInfo.environment["SEATSIX_SYSTEM_PLAYER"] == "1"
let distributionBuild = systemPlayer || decoderPrefix != nil

let package = Package(
    name: "Seat",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SeatCore", targets: ["SeatCore"]),
        .library(name: "SeatPlayback", targets: ["SeatPlayback"]),
        .executable(name: "Seat", targets: ["SeatApp"]),
        .executable(name: "SeatProbe", targets: ["SeatProbe"])
    ],
    dependencies: [
        .package(url: "https://github.com/cayde-6/TinyASRSwift.git",
                 revision: "f85bf5ba860e70cf0ba51b54688661e005a03873")
    ],
    targets: [
        .target(name: "SeatCore"),
        .target(name: "CMPV",
                exclude: [systemPlayer ? "CMPV.c" : "SystemPlayer.c"],
                cSettings: systemPlayer ? [] : [.unsafeFlags(["-I" + mpvPrefix + "/include"])],
                linkerSettings: systemPlayer ? [] : [.unsafeFlags(["-L" + mpvPrefix + "/lib"]),
                                                      .linkedLibrary("mpv"), .linkedFramework("OpenGL")]),
        .target(name: "SeatPlayback", dependencies: ["CMPV"], linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("OpenGL")]),
        .executableTarget(name: "SeatApp", dependencies: [
                            "SeatCore", "SeatPlayback", .product(name: "TinyASR", package: "TinyASRSwift")
                          ],
                          exclude: distributionBuild ? ["Resources"] : [],
                          resources: distributionBuild ? [] : [.process("Resources")]),
        .executableTarget(name: "SeatProbe", dependencies: ["SeatCore", "SeatPlayback"]),
        .testTarget(name: "SeatPlaybackTests", dependencies: ["SeatPlayback"], path: "tests/SeatPlaybackTests"),
        .testTarget(name: "SeatCoreTests", dependencies: ["SeatCore"], path: "tests/SeatCoreTests"),
        .testTarget(name: "SeatAppTests", dependencies: ["SeatApp"], path: "tests/SeatAppTests",
                    swiftSettings: systemPlayer ? [.define("SEATSIX_SYSTEM_PLAYER")] : []),
        .testTarget(name: "SeatProbeTests", dependencies: ["SeatProbe"], path: "tests/SeatProbeTests")
    ],
    swiftLanguageVersions: [.v5]
)

// A development checkout can also contain an independent playback lab.
let labPath = "work/vidhub-player/20261118-local/replica"
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
if !distributionBuild, FileManager.default.fileExists(atPath: root.appendingPathComponent(labPath).path) {
    package.products.append(.executable(name: "SeatLab", targets: ["SeatLab"]))
    package.targets.append(.executableTarget(name: "SeatLab", dependencies: ["SeatCore", "SeatPlayback"],
                                             path: labPath))
    package.targets.append(.testTarget(name: "SeatLabTests", dependencies: ["SeatLab"], path: "tests/SeatLabTests"))
}
