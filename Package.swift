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
//
// TimelineElevenLabs generates missing ElevenLabs takes through SwiftElevenLabs.
// It sits behind the `ElevenLabs` trait, which is off by default, so the default
// build never compiles against SwiftElevenLabs. Enable it with
// `swift build --traits ElevenLabs` (or `traits: ["ElevenLabs"]` on the dependency).
// SwiftPM prunes a dependency that only trait-gated targets use, so with the
// trait off it is never fetched. Keep it out of `Package.resolved`: a pin there
// would make every default build fetch it anyway.
let package = Package(
	name: "SwiftTimeline",
	platforms: [
		.macOS(.v13),
		.iOS(.v16)
	],
	products: [
		.library(name: "Timeline", targets: ["Timeline"]),
		.library(name: "TimelineMP3", targets: ["TimelineMP3"]),
		.library(name: "TimelineElevenLabs", targets: ["TimelineElevenLabs"]),
		.executable(name: "timeline", targets: ["TimelineCLI"])
	],
	traits: [
		.trait(name: "ElevenLabs", description: "Generate missing ElevenLabs takes with SwiftElevenLabs (`timeline mix --generate`).")
	],
	dependencies: [
		.package(url: "https://github.com/apple/swift-argument-parser", from: "1.3.0"),
		.package(url: "https://github.com/Cocoanetics/SwiftElevenLabs", from: "1.0.0")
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
		.target(
			name: "TimelineElevenLabs",
			dependencies: [
				"Timeline",
				.product(name: "ElevenLabs", package: "SwiftElevenLabs", condition: .when(traits: ["ElevenLabs"]))
			],
			path: "Sources/TimelineElevenLabs"
		),
		.executableTarget(
			name: "TimelineCLI",
			dependencies: [
				"Timeline",
				"TimelineMP3",
				"TimelineElevenLabs",
				.product(name: "ArgumentParser", package: "swift-argument-parser"),
				.product(name: "ElevenLabs", package: "SwiftElevenLabs", condition: .when(traits: ["ElevenLabs"]))
			],
			path: "Sources/TimelineCLI",
			plugins: [
				.plugin(name: "TimelineVersionPlugin")
			]
		),
		.plugin(
			// Named for this package: SwiftElevenLabs has its own `VersionGeneratorPlugin`,
			// and target names must be unique across the package graph.
			name: "TimelineVersionPlugin",
			capability: .buildTool()
		),
		.testTarget(
			name: "TimelineTests",
			dependencies: [
				"Timeline",
				.target(name: "TimelineCLI", condition: .when(platforms: [.macOS]))
			],
			path: "Tests/TimelineTests",
			resources: [
				.copy("Fixtures")
			]
		),
		.testTarget(
			name: "TimelineMP3Tests",
			dependencies: ["TimelineMP3", "Timeline"],
			path: "Tests/TimelineMP3Tests"
		),
		.testTarget(
			name: "TimelineElevenLabsTests",
			dependencies: [
				"TimelineElevenLabs",
				"Timeline",
				.product(name: "ElevenLabs", package: "SwiftElevenLabs", condition: .when(traits: ["ElevenLabs"]))
			],
			path: "Tests/TimelineElevenLabsTests"
		)
	]
)
