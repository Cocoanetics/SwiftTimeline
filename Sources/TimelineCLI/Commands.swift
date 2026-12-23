import ArgumentParser
import Foundation
import Timeline

struct MixCommand: AsyncParsableCommand {
	static let configuration = CommandConfiguration(
		commandName: "mix",
		abstract: "Render a project's tracks to one audio file (offline, deterministic).",
		discussion: """
		The output type follows the extension: .wav/.aif (PCM, 24-bit by default), .caf (Apple Lossless), \
		.flac, .m4a (AAC with chapters and cover) or .mp3 (needs LAME: brew install lame).
		"""
	)

	@Argument(help: "The project file (ClawdCast project.json).")
	var project: String

	@Option(name: .shortAndLong, help: "Output file.")
	var output: String

	@Option(name: .long, help: "Render sample rate in Hz (default: master.sample_rate or 48000).")
	var sampleRate: Double?

	@Option(name: .long, help: "Render channels, 1 or 2 (default: master.channels or 2).")
	var channels: Int?

	@OptionGroup var encoding: EncodingOptions

	@Flag(name: .long, help: "Generate missing ElevenLabs takes first (needs ELEVENLABS_API_KEY; existing takes are kept).")
	var generate = false

	@Flag(name: .long, help: "Print the render report as JSON.")
	var json = false

	func run() async throws {
		let project = try Project.load(contentsOf: URL(fileURLWithPath: project))
		let renderer = MixRenderer(project: project, resolver: try generate ? ElevenLabsGeneration.resolver() : FileClipSourceResolver())
		let plan = try await renderer.plan(sampleRate: sampleRate, channelCount: channels)
		let url = URL(fileURLWithPath: output)
		try AudioOutput.checkNotOverwriting(url, inputs: plan.placements.map(\.url) + [URL(fileURLWithPath: self.project)])
		let metadata = AudioOutputFormat(url: url)?.carriesMetadata == true
			? try OutputMetadata(project: project, duration: plan.duration)
			: OutputMetadata()
		let sink = try encoding.makeSink(url: url, sampleRate: plan.sampleRate, channelCount: plan.channelCount, metadata: metadata)
		let report = try await renderer.render(plan: plan, to: sink)
		if json {
			try printJSON(report)
		} else {
			for warning in report.warnings {
				warn(warning)
			}
			let format = "\(Int(report.sampleRate)) Hz, \(report.channels) ch"
			print("\(url.lastPathComponent): \(report.clips) clips, \(String(format: "%.3f", report.duration)) s, \(format), peak \(formatted(report.samplePeak, "dBFS"))")
			if report.samplePeak > 0 {
				warn("the mix peaks above 0 dBFS; fixed-point output clips. Lower master.volume or master it.")
			}
		}
	}
}

struct MeasureCommand: AsyncParsableCommand {
	static let configuration = CommandConfiguration(
		commandName: "measure",
		abstract: "Measure integrated loudness, loudness range, true peak and duration (EBU R128 / ITU-R BS.1770-4)."
	)

	@Argument(help: "Audio files.")
	var files: [String]

	@Flag(name: .long, help: "Print JSON (an object for one file, an array for several).")
	var json = false

	func run() async throws {
		var results: [LoudnessMeasurement] = []
		for file in files {
			let measurement = try LoudnessMeter.measure(url: URL(fileURLWithPath: file))
			results.append(measurement)
			if !json {
				if files.count > 1 { print("\(file):") }
				print("  Integrated loudness: \(formatted(measurement.integratedLoudness, "LUFS"))")
				print("  Loudness range:      \(formatted(measurement.loudnessRange, "LU"))")
				print("  True peak:           \(formatted(measurement.truePeak, "dBTP"))")
				print("  Sample peak:         \(formatted(measurement.samplePeak, "dBFS"))")
				print("  Duration:            \(String(format: "%.3f", measurement.duration)) s (\(Int(measurement.sampleRate)) Hz, \(measurement.channels) ch)")
			}
		}
		if json {
			if results.count == 1 {
				try printJSON(results[0])
			} else {
				try printJSON(results)
			}
		}
	}
}

struct MasterCommand: AsyncParsableCommand {
	static let configuration = CommandConfiguration(
		commandName: "master",
		abstract: "Bring a file to a loudness target with one gain, then limit its true peak (two-pass).",
		discussion: """
		No dynamic normalisation: pass one measures, pass two applies a single gain and a look-ahead \
		true-peak limiter. Tags, chapters and cover for .m4a/.mp3 come from --project (and --cover/--title).
		"""
	)

	@Argument(help: "Input audio file (typically the mix).")
	var input: String

	// `.unconditional`: negative values (`--lufs -20`) are values, not flags.
	@Option(name: .long, parsing: .unconditional, help: "Target integrated loudness in LUFS.")
	var lufs: Double = -16

	@Option(name: .long, parsing: .unconditional, help: "True-peak ceiling in dBTP.")
	var truePeak: Double = -1

	@Option(name: .shortAndLong, help: "Output file.")
	var output: String

	@Option(name: .long, help: "Project file to take metadata, chapters and cover from.")
	var project: String?

	@Option(name: .long, help: "Cover image (JPEG or PNG); overrides the project's.")
	var cover: String?

	@Option(name: .long, help: "Title tag; overrides the project's.")
	var title: String?

	@OptionGroup var encoding: EncodingOptions

	@Flag(name: .long, help: "Print the mastering report as JSON.")
	var json = false

	func run() async throws {
		let inputURL = URL(fileURLWithPath: input)
		let outputURL = URL(fileURLWithPath: output)
		try AudioOutput.checkNotOverwriting(outputURL, inputs: [inputURL] + [project, cover].compactMap { $0.map(URL.init(fileURLWithPath:)) })
		if AudioOutputFormat(url: outputURL) == .mp3 {
			let channels = try AudioFileReader(url: inputURL).channelCount
			guard channels <= 2 else {
				throw TimelineError.unsupportedOutput("MP3 holds mono or stereo; downmix the \(channels)-channel input to stereo first")
			}
		}
		var metadata = OutputMetadata()
		if AudioOutputFormat(url: outputURL)?.carriesMetadata == true {
			let duration = try AudioFileReader(url: inputURL).duration
			if let project {
				metadata = try OutputMetadata(project: Project.load(contentsOf: URL(fileURLWithPath: project)), duration: duration)
			}
			if let cover {
				metadata.cover = try Data(contentsOf: URL(fileURLWithPath: cover))
			}
			if let title {
				var tags = metadata.metadata ?? Metadata()
				tags.title = title
				metadata.metadata = tags
			}
		}
		// A mono MP3 is mastered on the downmix, so the target holds for the file.
		let mono = AudioOutputFormat(url: outputURL) == .mp3 && encoding.mp3Preset.isMono
		let settings = Mastering.Settings(targetLoudness: lufs, truePeakCeiling: truePeak, downmixToMono: mono)
		let report = try await Mastering.master(input: inputURL, settings: settings) { sampleRate, channels in
			try encoding.makeSink(url: outputURL, sampleRate: sampleRate, channelCount: channels, metadata: metadata)
		}
		if json {
			try printJSON(report)
		} else {
			print("Input:  \(formatted(report.input.integratedLoudness, "LUFS")), LRA \(formatted(report.input.loudnessRange, "LU")), true peak \(formatted(report.input.truePeak, "dBTP"))")
			print("Gain:   \(String(format: "%+.2f", report.gain)) dB, limiter up to \(String(format: "%.2f", report.maximumGainReduction)) dB at \(String(format: "%.2f", report.limiterCeiling)) dBTP")
			print("Output: \(formatted(report.output.integratedLoudness, "LUFS")), LRA \(formatted(report.output.loudnessRange, "LU")), true peak \(formatted(report.output.truePeak, "dBTP"))")
			if let format = AudioOutputFormat(url: outputURL), format == .m4a || format == .mp3 {
				print("Note: the figures are for the signal before \(format == .mp3 ? "MP3" : "AAC") encoding; run `timeline measure` on \(outputURL.lastPathComponent) to check the encoded file.")
			}
		}
	}
}

struct ChaptersCommand: AsyncParsableCommand {
	static let configuration = CommandConfiguration(
		commandName: "chapters",
		abstract: "List a project's chapters (explicit `chapters` and clips with `chapter`)."
	)

	enum Format: String, ExpressibleByArgument, CaseIterable {
		case json
		case txt
		case ffmetadata
	}

	@Argument(help: "The project file.")
	var project: String

	@Option(name: .long, help: "json (Podcasting 2.0 chapters), txt (HH:MM:SS Title) or ffmetadata.")
	var format: Format = .json

	@Option(name: .shortAndLong, help: "Output file (default: standard output).")
	var output: String?

	func run() async throws {
		let project = try Project.load(contentsOf: URL(fileURLWithPath: project))
		if let output {
			try AudioOutput.checkNotOverwriting(URL(fileURLWithPath: output), inputs: [URL(fileURLWithPath: self.project)])
		}
		let plan = try await MixPlan.make(project: project)
		let markers = ChapterMarkers.markers(for: project, duration: plan.duration)
		switch format {
		case .json:
			try emit((String(bytes: ChapterMarkers.podcastJSON(markers), encoding: .utf8) ?? "") + "\n", to: output)
		case .txt:
			try emit(ChapterMarkers.plainText(markers), to: output)
		case .ffmetadata:
			try emit(ChapterMarkers.ffmetadata(markers, metadata: project.metadata), to: output)
		}
	}
}

struct SubtitlesCommand: AsyncParsableCommand {
	static let configuration = CommandConfiguration(
		commandName: "subtitles",
		abstract: "Write subtitles from clip `text`, timed by each clip's `alignment` when given."
	)

	enum Format: String, ExpressibleByArgument, CaseIterable {
		case srt
		case vtt
	}

	@Argument(help: "The project file.")
	var project: String

	@Option(name: .long, help: "srt or vtt (default: from the output extension, else srt).")
	var format: Format?

	@Option(name: .shortAndLong, help: "Output file (default: standard output).")
	var output: String?

	@Option(name: .long, help: "Maximum characters per cue.")
	var maxCharacters: Int = 84

	@Flag(name: .long, help: "Prefix each cue with the speaker (clip `speaker` or track name).")
	var speakers = false

	func run() async throws {
		let project = try Project.load(contentsOf: URL(fileURLWithPath: project))
		if let output {
			try AudioOutput.checkNotOverwriting(URL(fileURLWithPath: output), inputs: [URL(fileURLWithPath: self.project)])
		}
		let plan = try await MixPlan.make(project: project)
		let options = Subtitles.Options(maxCharacters: maxCharacters, includeSpeaker: speakers)
		let cues = try Subtitles.cues(project: project, plan: plan, options: options)
		let chosen = format ?? (output.map { URL(fileURLWithPath: $0).pathExtension.lowercased() == "vtt" } == true ? .vtt : .srt)
		try emit(chosen == .vtt ? Subtitles.webVTT(cues) : Subtitles.srt(cues), to: output)
	}
}
