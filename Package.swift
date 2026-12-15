// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "HyMeeting",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git",
                 exact: "0.18.7", traits: ["Diarizer"])
    ],
    targets: [
        .executableTarget(name: "MeetingDiarize",
                          dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
                          path: "Diarization")
    ]
)
