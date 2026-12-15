// swift-tools-version:6.2
import PackageDescription

// SwiftTimeline renders a JSON timeline (ClawdCast's `project.json`) with
// AVFoundation, so every target is Apple-only. The library is the general AV
// timeline model plus the audio renderer, loudness meter, mastering chain and
// encoders; `timeline` is the command-line front end.
//
// MP3 lives in its own target. Apple ships no MP3 encoder, so TimelineMP3 loads
// LAME (LGPL) at run time with `dlopen` instead of linking it. Nothing about LAME
// is needed to build the package: the default build stays dependency-free, and
// MP3 output works once `libmp3lame` is installed (`brew install lame`).
let package = Package(
	name: "SwiftTimeline",
	platforms: [
		.macOS(.v13),
		.iOS(.v16)
	],
	products: [
		.library(name: "Timeline", targets: ["Timeline"]),
		.library(name: "TimelineMP3", targets: ["TimelineMP3"]),
		.executable(name: "timeline", targets: ["TimelineCLI"])
	],
	dependencies: [
		.package(url: "https://github.com/apple/swift-argument-parser", from: "1.3.0")
	],
	targets: [
		.target(
			name: "Timeline",
			path: "Sources/Timeline"
		),
		.target(
			name: "TimelineMP3",
			dependencies: ["Timeline"],
			path: "Sources/TimelineMP3"
		),
		.executableTarget(
			name: "TimelineCLI",
			dependencies: [
				"Timeline",
				"TimelineMP3",
				.product(name: "ArgumentParser", package: "swift-argument-parser")
			],
			path: "Sources/TimelineCLI",
			plugins: [
				.plugin(name: "VersionGeneratorPlugin")
			]
		),
		.plugin(
			name: "VersionGeneratorPlugin",
			capability: .buildTool()
		),
		.testTarget(
			name: "TimelineTests",
			dependencies: ["Timeline"],
			path: "Tests/TimelineTests",
			resources: [
				.copy("Fixtures")
			]
		),
		.testTarget(
			name: "TimelineMP3Tests",
			dependencies: ["TimelineMP3", "Timeline"],
			path: "Tests/TimelineMP3Tests"
		)
	]
)
