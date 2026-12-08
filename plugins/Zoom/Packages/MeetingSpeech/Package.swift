// swift-tools-version: 6.2
import PackageDescription

/// On-device speech for recorded meetings: transcription (Parakeet) and who-spoke-when with
/// voiceprints (pyannote), through FluidAudio. `MeetingSpeech` is what the plugin links: the
/// engine protocol, reading recordings, and the client of the `dash-speech` helper process.
/// `MeetingSpeechFluid` (FluidAudio, Core ML) is linked only into the helper, so the models and
/// their memory never enter Dash's process. Only the Diarizer trait: FluidAudio's text to speech
/// and its prebuilt text-normalisation framework stay out.
let package = Package(
    name: "MeetingSpeech",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "MeetingSpeech", targets: ["MeetingSpeech"]),
        .library(name: "MeetingSpeechFluid", targets: ["MeetingSpeechFluid"]),
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.4", traits: ["Diarizer"]),
    ],
    targets: [
        .target(name: "MeetingSpeech"),
        .target(name: "MeetingSpeechFluid", dependencies: ["MeetingSpeech", .product(name: "FluidAudio", package: "FluidAudio")]),
        .testTarget(name: "MeetingSpeechTests", dependencies: ["MeetingSpeech"]),
    ]
)
