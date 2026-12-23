import AVFoundation
import CoreGraphics
import Foundation
import Testing
@testable import Timeline

@Suite("Video render")
struct VideoTests {
	/// The pixels of an image as 8-bit sRGB, rows from the top.
	struct Pixels {
		let width: Int
		let height: Int
		let bytes: [UInt8]

		init(_ image: CGImage) {
			width = image.width
			height = image.height
			var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
			bytes.withUnsafeMutableBytes { buffer in
				let context = CGContext(
					data: buffer.baseAddress,
					width: image.width,
					height: image.height,
					bitsPerComponent: 8,
					bytesPerRow: image.width * 4,
					space: Drawing.colorSpace,
					bitmapInfo: Drawing.bitmapInfo
				)
				context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
			}
			self.bytes = bytes
		}

		/// Red, green and blue at a pixel, counted from the top-left.
		func rgb(_ x: Int, _ y: Int) -> [Int] {
			let offset = (y * width + x) * 4
			return [Int(bytes[offset + 2]), Int(bytes[offset + 1]), Int(bytes[offset])]
		}

		func rgb(_ point: CGPoint) -> [Int] {
			rgb(Int(point.x), Int(point.y))
		}

		/// Mean absolute difference per colour channel, 0…255.
		func difference(from other: Pixels) -> Double {
			var total = 0
			var count = 0
			for index in stride(from: 0, to: min(bytes.count, other.bytes.count), by: 4) {
				for channel in 0..<3 {
					total += abs(Int(bytes[index + channel]) - Int(other.bytes[index + channel]))
					count += 1
				}
			}
			return Double(total) / Double(max(count, 1))
		}
	}

	private let background = [18, 21, 28]
	private let hostColor = [232, 85, 61]
	private let guestColor = [47, 125, 246]

	private func close(_ color: [Int], _ expected: [Int], within tolerance: Int) -> Bool {
		zip(color, expected).allSatisfy { abs($0 - $1) <= tolerance }
	}

	/// A speaker colour at the bar track's 25 % over the background.
	private func dimmed(_ color: [Int]) -> [Int] {
		zip(color, background).map { Int((0.25 * Double($0) + 0.75 * Double($1)).rounded()) }
	}

	private func distance(_ color: [Int], _ other: [Int]) -> Int {
		zip(color, other).map { abs($0 - $1) }.reduce(0, +)
	}

	/// Host (red avatar) speaks 0–1 s, Guest (no avatar) 1.5–2.5 s; Producer has no audio.
	private func makePodcast() throws -> (project: Project, directory: URL) {
		let directory = try Signals.temporaryDirectory()
		try Signals.writeWAV(Signals.sine(frequency: 440, level: -12, seconds: 1), to: directory.appendingPathComponent("host.wav"))
		try Signals.writeWAV(Signals.sine(frequency: 660, level: -12, seconds: 1), to: directory.appendingPathComponent("guest.wav"))
		try Signals.writePNG(red: 255, green: 0, blue: 0, to: directory.appendingPathComponent("host.png"))
		let project = Project(
			tracks: [
				Track(name: "Speakers", kind: .speakerMetadata, clips: [
					Clip(file: "host.png", start: 0, text: "Host"),
					Clip(start: 0, text: "Guest"),
					Clip(start: 0, text: "Producer")
				]),
				Track(name: "Host", clips: [Clip(file: "host.wav", start: 0)]),
				Track(name: "Guest", clips: [Clip(file: "guest.wav", start: 1.5)])
			],
			baseURL: directory
		)
		return (project, directory)
	}

	/// The plan and track levels of a mix rendered to memory.
	private func mix(_ project: Project) async throws -> (MixPlan, TrackLevels) {
		let renderer = MixRenderer(project: project)
		let plan = try await renderer.plan()
		let recorder = TrackLevelRecorder()
		_ = try await renderer.render(plan: plan, to: MemoryAudioSink(channelCount: plan.channelCount), levels: recorder)
		return (plan, recorder.levels)
	}

	private func speakerPanel(_ scene: VideoScene) -> VideoScene.SpeakerPanel? {
		for layer in scene.layers {
			if case .speakers(let panel) = layer {
				return panel
			}
		}
		return nil
	}

	private func barPoint(_ card: VideoScene.SpeakerCard, at fraction: CGFloat) -> CGPoint {
		CGPoint(x: card.barRect.minX + card.barRect.width * fraction, y: card.barRect.midY)
	}

	/// A movie's frame at a time, decoded.
	private func frame(of url: URL, at seconds: Double) async throws -> Pixels {
		let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
		generator.requestedTimeToleranceBefore = .zero
		generator.requestedTimeToleranceAfter = .zero
		let (image, _) = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600))
		return Pixels(image)
	}

	/// A silent H.264 movie of one colour, 64×36 at 10 fps, tagged Rec. 709.
	///
	/// `transferFunction` says what the colour's bytes mean: sRGB values, which the
	/// encoder converts, or the Rec. 709 values a camera stores.
	private func writeMovie(
		to url: URL,
		seconds: Int,
		red: UInt8,
		green: UInt8,
		blue: UInt8,
		transferFunction: CFString = kCVImageBufferTransferFunction_sRGB
	) async throws {
		let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
		let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
			AVVideoCodecKey: AVVideoCodecType.h264,
			AVVideoWidthKey: 64,
			AVVideoHeightKey: 36,
			AVVideoColorPropertiesKey: [
				AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
				AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
				AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
			]
		])
		input.expectsMediaDataInRealTime = false
		let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
			kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
			kCVPixelBufferWidthKey as String: 64,
			kCVPixelBufferHeightKey as String: 36
		])
		writer.add(input)
		#expect(writer.startWriting())
		writer.startSession(atSourceTime: .zero)
		for index in 0..<seconds * 10 {
			while !input.isReadyForMoreMediaData {
				try await Task.sleep(nanoseconds: 1_000_000)
			}
			var created: CVPixelBuffer?
			CVPixelBufferPoolCreatePixelBuffer(nil, try #require(adaptor.pixelBufferPool), &created)
			let buffer = try #require(created)
			CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
			CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, transferFunction, .shouldPropagate)
			CVPixelBufferLockBaseAddress(buffer, [])
			let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
			let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
			for row in 0..<36 {
				for column in 0..<64 {
					let offset = row * bytesPerRow + column * 4
					base[offset] = blue
					base[offset + 1] = green
					base[offset + 2] = red
					base[offset + 3] = 255
				}
			}
			CVPixelBufferUnlockBaseAddress(buffer, [])
			#expect(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: 10)))
		}
		input.markAsFinished()
		await writer.finishWriting()
		#expect(writer.status == .completed)
	}

	/// The grey of frame `index` of ``writeTake(to:seconds:soundFrom:)``: 12 levels a frame apart.
	private func takeGrey(_ index: Int) -> Int {
		10 + 12 * index
	}

	/// A filmed take, 64×36 at 10 fps: every frame its own grey (``takeGrey(_:)``),
	/// and a tone from `soundFrom` seconds into the file to the end, as when a
	/// camera's sound starts after its picture.
	private func writeTake(to url: URL, seconds: Int, soundFrom: Double) async throws {
		let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
		let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
			AVVideoCodecKey: AVVideoCodecType.h264,
			AVVideoWidthKey: 64,
			AVVideoHeightKey: 36,
			AVVideoColorPropertiesKey: [
				AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
				AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
				AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
			]
		])
		video.expectsMediaDataInRealTime = false
		let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
			kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
			kCVPixelBufferWidthKey as String: 64,
			kCVPixelBufferHeightKey as String: 36
		])
		let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
			AVFormatIDKey: kAudioFormatLinearPCM,
			AVSampleRateKey: 48000,
			AVNumberOfChannelsKey: 1,
			AVLinearPCMBitDepthKey: 32,
			AVLinearPCMIsFloatKey: true,
			AVLinearPCMIsBigEndianKey: false,
			AVLinearPCMIsNonInterleaved: false
		])
		audio.expectsMediaDataInRealTime = false
		writer.add(video)
		writer.add(audio)
		#expect(writer.startWriting())
		writer.startSession(atSourceTime: .zero)
		let format = try PCMSampleBuffer.formatDescription(sampleRate: 48000, channelCount: 1, url: url)
		let tone = Signals.sine(frequency: 440, level: -12, seconds: Double(seconds) - soundFrom, channels: 1)
		let soundStart = Int64((soundFrom * 48000).rounded())
		var frame = 0
		var written = 0
		while frame < seconds * 10 || written < tone.frameCount {
			if frame < seconds * 10, video.isReadyForMoreMediaData {
				var created: CVPixelBuffer?
				CVPixelBufferPoolCreatePixelBuffer(nil, try #require(adaptor.pixelBufferPool), &created)
				let buffer = try #require(created)
				CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
				CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
				CVPixelBufferLockBaseAddress(buffer, [])
				let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
				let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
				let grey = UInt8(takeGrey(frame))
				for row in 0..<36 {
					for column in 0..<64 {
						let offset = row * bytesPerRow + column * 4
						(base[offset], base[offset + 1], base[offset + 2], base[offset + 3]) = (grey, grey, grey, 255)
					}
				}
				CVPixelBufferUnlockBaseAddress(buffer, [])
				#expect(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 10)))
				frame += 1
				if frame == seconds * 10 {
					video.markAsFinished()
				}
			} else if written < tone.frameCount, audio.isReadyForMoreMediaData {
				let end = min(written + 4800, tone.frameCount)
				let chunk = AudioChunk(channels: [Array(tone.channels[0][written..<end])])
				#expect(audio.append(try PCMSampleBuffer.make(chunk, format: format, at: soundStart + Int64(written), sampleRate: 48000, url: url)))
				written = end
				if written == tone.frameCount {
					audio.markAsFinished()
				}
			} else {
				try await Task.sleep(nanoseconds: 1_000_000)
			}
		}
		await writer.finishWriting()
		#expect(writer.status == .completed)
	}

	// MARK: - The format

	@Test("Video keys decode, round-trip and report bad values")
	func keys() throws {
		let json = """
		{
		  "video": {"width": 1280, "height": 720, "fps": 25, "background": "#102030"},
		  "tracks": [
		    {"name": "Speakers", "type": "speaker_metadata", "clips": [
		      {"file": "host.png", "start": 0, "text": "Host", "color": "#E8553D",
		       "style": {"font": "Avenir Next", "size": 0.04, "color": "#FFF", "background": "#00000080", "align": "left"}},
		      {"start": 0, "text": "Oliver", "speaker": "Guest", "rect": [0.7, 0.1, 0.25, 0.5]}
		    ]},
		    {"name": "Logo", "type": "image", "clips": [{"type": "image", "file": "logo.png", "start": 0, "rect": [0.85, 0.05, 0.1, 0.1], "fit": "contain"}]}
		  ]
		}
		"""
		let project = try JSONDecoder().decode(Project.self, from: Data(json.utf8))
		#expect(project.video == VideoSettings(width: 1280, height: 720, fps: 25, background: RGBAColor(hex: "#102030")))
		let host = project.tracks[0].clips[0]
		#expect(host.color?.hex == "#E8553D")
		#expect(host.style == TextStyle(
			font: "Avenir Next",
			size: 0.04,
			color: RGBAColor(red: 1, green: 1, blue: 1),
			background: RGBAColor(red: 0, green: 0, blue: 0, alpha: 128.0 / 255),
			align: .left
		))
		#expect(project.tracks[0].clips[1].rect == FrameRect(x: 0.7, y: 0.1, width: 0.25, height: 0.5))
		#expect(project.tracks[1].clips[0].fit == .contain)
		#expect(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project)) == project)
		#expect(VideoFormat(project: project) == VideoFormat(width: 1280, height: 720, fps: 25, background: RGBAColor(red: 16.0 / 255, green: 32.0 / 255, blue: 48.0 / 255)))

		let badClips = [
			##"{"color": "red"}"##,
			##"{"color": "#12345"}"##,
			##"{"rect": [0, 0, 1]}"##,
			##"{"rect": [0, 0, 0, 1]}"##,
			##"{"fit": "fill"}"##,
			##"{"style": {"align": "justify"}}"##
		]
		for clip in badClips {
			#expect(throws: DecodingError.self, "\(clip)") {
				try JSONDecoder().decode(Project.self, from: Data(#"{"tracks": [{"name": "A", "clips": [\#(clip)]}]}"#.utf8))
			}
		}
	}

	@Test("Colours read #RGB, #RGBA, #RRGGBB and #RRGGBBAA")
	func colors() {
		#expect(RGBAColor(hex: "#F80") == RGBAColor(hex: "#FF8800"))
		#expect(RGBAColor(hex: "ff880080")?.alpha == 128.0 / 255)
		#expect(RGBAColor(hex: "#F808")?.hex == "#FF880088")
		#expect(RGBAColor(hex: " #E8553D ")?.hex == "#E8553D")
		for bad in ["", "#", "#12", "#12345", "#GGGGGG", "+FFFFF", "#FFFFFFFFF"] {
			#expect(RGBAColor(hex: bad) == nil, "\(bad)")
		}
	}

	@Test("Frame formats are validated; movie types follow the extension")
	func formats() throws {
		try VideoFormat().validate()
		#expect(throws: TimelineError.self) { try VideoFormat(width: 1921).validate() }
		#expect(throws: TimelineError.self) { try VideoFormat(height: 8).validate() }
		#expect(throws: TimelineError.self) { try VideoFormat(fps: 0).validate() }
		// H.264's largest frame is 8192×4320; at 8192×8192 the encoder stops responding instead of failing.
		try VideoFormat(width: 8192, height: 4320).validate()
		#expect(throws: TimelineError.self) { try VideoFormat(width: 8192, height: 8192).validate() }
		#expect(VideoFormat(fps: 30).frameCount(for: 10) == 300)
		#expect(VideoFormat(fps: 30).frameCount(for: 10.01) == 301)
		#expect(try VideoRenderer.fileType(for: URL(fileURLWithPath: "/tmp/x.MP4")) == .mp4)
		#expect(try VideoRenderer.fileType(for: URL(fileURLWithPath: "/tmp/x.mov")) == .mov)
		#expect(throws: TimelineError.self) { try VideoRenderer.fileType(for: URL(fileURLWithPath: "/tmp/x.avi")) }
	}

	// MARK: - Levels

	@Test("Track levels: one RMS value per 10 ms for every mixed track, without changing the mix")
	func trackLevels() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		// 1 kHz: whole cycles in every 10 ms, so each value is the sine's RMS.
		try Signals.writeWAV(Signals.sine(frequency: 1000, level: -12, seconds: 1), to: directory.appendingPathComponent("a.wav"))
		let project = Project(
			tracks: [
				Track(name: "A", clips: [Clip(file: "a.wav", start: 0.5)]),
				Track(name: "B", volume: .linear(0.5), clips: [Clip(file: "a.wav", start: 0, duration: 0.25)])
			],
			baseURL: directory
		)
		let renderer = MixRenderer(project: project)
		let plan = try await renderer.plan()
		let recorder = TrackLevelRecorder()
		let recorded = MemoryAudioSink(channelCount: 2)
		_ = try await renderer.render(plan: plan, to: recorded, levels: recorder)
		let plain = MemoryAudioSink(channelCount: 2)
		_ = try await renderer.render(plan: plan, to: plain)
		#expect(recorded.channels == plain.channels)

		let levels = recorder.levels
		#expect(levels.interval == 0.01)
		#expect(levels.rms[0]?.count == 150)
		#expect(levels.rms[1]?.count == 150)
		let rms = Float(pow(10, -12.0 / 20) / 2.0.squareRoot())
		#expect(levels.level(track: 0, at: 0.2) == 0)
		#expect(abs(levels.level(track: 0, at: 1.0) - rms) < 1e-3)
		#expect(abs(levels.level(track: 1, at: 0.1) - rms / 2) < 1e-3)
		#expect(levels.level(track: 1, at: 0.5) == 0)
		#expect(levels.level(track: 7, at: 1) == 0)
	}

	@Test("Each speaker's bar follows their own clips: it rises at once and falls at 60 dB/s")
	func speakerLevels() async throws {
		let (project, directory) = try makePodcast()
		defer { try? FileManager.default.removeItem(at: directory) }
		let (plan, levels) = try await mix(project)
		let scene = try await VideoScene.make(project: project, plan: plan, levels: levels, format: VideoFormat(width: 640, height: 360, fps: 10))
		#expect(scene.frameCount == 25)
		#expect(scene.speakerCount == 3)
		#expect(scene.warnings.count == 1)
		#expect(scene.warnings.first?.contains("\"Producer\"") == true)
		let bars = try #require(speakerPanel(scene)).levels
		#expect(abs(bars[0][5] - 1) < 1e-4)
		#expect(bars[1][5] == 0)
		// Silent from frame 10: 6 dB per frame (of 30) below the loudest.
		#expect(abs(bars[0][10] - 0.8) < 1e-4)
		#expect(abs(bars[0][12] - 0.4) < 1e-4)
		#expect(bars[0][15] == 0)
		#expect(abs(bars[1][20] - 1) < 1e-4)
		#expect(bars[2].allSatisfy { $0 == 0 })
	}

	@Test("A clip's `speaker` drives that speaker's bar, even on a shared track")
	func sharedTrack() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		try Signals.writeWAV(Signals.sine(frequency: 440, level: -12, seconds: 1), to: directory.appendingPathComponent("a.wav"))
		let project = Project(
			tracks: [
				Track(name: "Speakers", kind: .speakerMetadata, clips: [
					Clip(start: 0, text: "Ada Lovelace", speaker: "ada"),
					Clip(start: 0, text: "Charles")
				]),
				Track(name: "Dialogue", clips: [
					Clip(file: "a.wav", start: 0, speaker: "Ada"),
					Clip(file: "a.wav", start: 2, speaker: "charles")
				])
			],
			baseURL: directory
		)
		let (plan, levels) = try await mix(project)
		let scene = try await VideoScene.make(project: project, plan: plan, levels: levels, format: VideoFormat(width: 640, height: 360, fps: 10))
		#expect(scene.warnings.isEmpty)
		let bars = try #require(speakerPanel(scene)).levels
		#expect(abs(bars[0][5] - 1) < 1e-4)
		#expect(bars[1][5] == 0)
		#expect(bars[0][25] == 0)
		#expect(abs(bars[1][25] - 1) < 1e-4)
	}

	// MARK: - Frames

	@Test("Frames: avatars, name plates and bars land where the layout puts them, the same every time")
	func frames() async throws {
		let (project, directory) = try makePodcast()
		defer { try? FileManager.default.removeItem(at: directory) }
		let (plan, levels) = try await mix(project)
		let scene = try await VideoScene.make(project: project, plan: plan, levels: levels, format: VideoFormat(width: 640, height: 360, fps: 10))
		let cards = try #require(speakerPanel(scene)?.segments.first?.cards)
		#expect(cards.count == 3)
		// A row, centred on the frame.
		#expect(cards[0].avatarRect.midX < cards[1].avatarRect.midX && cards[1].avatarRect.midX < cards[2].avatarRect.midX)
		#expect(abs(cards[1].avatarRect.midX - 320) <= 1)
		#expect(cards.allSatisfy { $0.plate != nil && $0.avatarRect.maxY < $0.plateRect.minY && $0.plateRect.maxY < $0.barRect.minY })

		let pixels = Pixels(try #require(scene.image(frame: 5)))
		#expect(pixels.rgb(2, 2) == background)
		// The host's avatar image; the guest's initials on their colour.
		#expect(close(pixels.rgb(CGPoint(x: cards[0].avatarRect.midX, y: cards[0].avatarRect.midY)), [255, 0, 0], within: 1))
		let guestAvatar = cards[1].avatarRect
		#expect(close(pixels.rgb(CGPoint(x: guestAvatar.minX + guestAvatar.width * 0.2, y: guestAvatar.midY)), guestColor, within: 1))
		// The host speaks: a full bar. The guest is silent: only the dim track.
		#expect(close(pixels.rgb(barPoint(cards[0], at: 0.9)), hostColor, within: 1))
		#expect(close(pixels.rgb(barPoint(cards[1], at: 0.9)), dimmed(guestColor), within: 2))

		let later = Pixels(try #require(scene.image(frame: 20)))
		#expect(close(later.rgb(barPoint(cards[0], at: 0.9)), dimmed(hostColor), within: 2))
		#expect(close(later.rgb(barPoint(cards[1], at: 0.9)), guestColor, within: 1))

		// Deterministic: the same frame gives the same bytes.
		#expect(Pixels(try #require(scene.image(frame: 5))).bytes == pixels.bytes)
	}

	@Test("Images and titles show in their rect for their time, with opacity fades")
	func imagesAndTitles() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		try Signals.writePNG(red: 0, green: 200, blue: 0, to: directory.appendingPathComponent("green.png"))
		let project = Project(
			tracks: [
				Track(name: "Pictures", kind: .image, clips: [
					Clip(kind: .image, file: "green.png", start: 1, duration: 2, fadeIn: 1, rect: FrameRect(x: 0.5, y: 0.5, width: 0.25, height: 0.25))
				]),
				Track(name: "Titles", kind: .title, clips: [
					Clip(kind: .title, start: 0, duration: 1, text: "Hello", style: TextStyle(background: RGBAColor(hex: "#FF0000")))
				])
			],
			baseURL: directory
		)
		let plan = try await MixPlan.make(project: project)
		#expect(plan.placements.isEmpty)
		let scene = try await VideoScene.make(project: project, plan: plan, levels: TrackLevels(interval: 0.01), format: VideoFormat(width: 640, height: 360, fps: 10))
		#expect(scene.frameCount == 30)
		func frame(_ index: Int) throws -> Pixels {
			Pixels(try #require(scene.image(frame: index)))
		}
		// Inside the image's rect, and on the title plate beside its text (the default lower band).
		let image = (x: 400, y: 225)
		let plate = (x: 40, y: 311)
		#expect(try frame(5).rgb(plate.x, plate.y) == [255, 0, 0])
		#expect(try frame(5).rgb(image.x, image.y) == background)
		#expect(try frame(15).rgb(plate.x, plate.y) == background)
		// Half way through the one-second fade-in.
		#expect(close(try frame(15).rgb(image.x, image.y), [9, 110, 14], within: 2))
		#expect(try frame(25).rgb(image.x, image.y) == [0, 200, 0])
		#expect(try frame(25).rgb(image.x - 100, image.y) == background)
	}

	// MARK: - Movies

	@Test("A podcast renders to an MP4: H.264 frames that match the drawn ones, and the AAC soundtrack")
	func podcastMovie() async throws {
		let (project, directory) = try makePodcast()
		defer { try? FileManager.default.removeItem(at: directory) }
		let renderer = MixRenderer(project: project)
		let plan = try await renderer.plan()
		let recorder = TrackLevelRecorder()
		let mixURL = directory.appendingPathComponent("mix.wav")
		_ = try await renderer.render(plan: plan, levels: recorder) { sampleRate, channels in
			try AudioOutput.makeSink(url: mixURL, sampleRate: sampleRate, channelCount: channels)
		}
		let format = VideoFormat(width: 640, height: 360, fps: 10)
		let url = directory.appendingPathComponent("episode.mp4")
		let report = try await VideoRenderer(project: project, plan: plan, levels: recorder.levels).render(
			to: url,
			soundtrack: mixURL,
			format: format,
			metadata: OutputMetadata(metadata: Metadata(title: "Episode 1"))
		)
		#expect(report.frames == 25)
		#expect(report.speakers == 3)
		#expect(abs(report.duration - 2.5) < 0.01)
		#expect(report.warnings.count == 1)

		let asset = AVURLAsset(url: url)
		let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
		let (size, rate, videoFormats) = try await video.load(.naturalSize, .nominalFrameRate, .formatDescriptions)
		#expect(size == CGSize(width: 640, height: 360))
		#expect(abs(rate - 10) < 0.5)
		#expect(videoFormats.first.map(CMFormatDescriptionGetMediaSubType) == kCMVideoCodecType_H264)
		let audio = try #require(try await asset.loadTracks(withMediaType: .audio).first)
		#expect(try await audio.load(.formatDescriptions).first.map(CMFormatDescriptionGetMediaSubType) == kAudioFormatMPEG4AAC)
		#expect(abs(try await asset.load(.duration).seconds - 2.5) < 0.1)
		let titles = try await asset.load(.metadata).filter { $0.identifier == .iTunesMetadataSongName }
		#expect(try await titles.first?.load(.stringValue) == "Episode 1")

		// The decoded picture is the drawn frame, give or take the compression.
		let scene = try await VideoScene.make(project: project, plan: plan, levels: recorder.levels, format: format)
		let cards = try #require(speakerPanel(scene)?.segments.first?.cards)
		let drawn = Pixels(try #require(scene.image(frame: 5)))
		let decoded = try await frame(of: url, at: 0.5)
		#expect(decoded.difference(from: drawn) < 3)
		let hostBar = decoded.rgb(barPoint(cards[0], at: 0.5))
		let guestBar = decoded.rgb(barPoint(cards[1], at: 0.5))
		#expect(close(hostBar, hostColor, within: 6))
		#expect(distance(hostBar, hostColor) < distance(hostBar, dimmed(hostColor)))
		#expect(distance(guestBar, dimmed(guestColor)) < distance(guestBar, guestColor))
	}

	@Test("A video clip's picture plays in its rect from its start; no soundtrack, no audio track")
	func videoClip() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		try await writeMovie(to: directory.appendingPathComponent("camera.mov"), seconds: 1, red: 0, green: 200, blue: 0)
		let project = Project(
			tracks: [Track(name: "Camera", kind: .video, clips: [
				Clip(kind: .video, file: "camera.mov", start: 0.5, rect: FrameRect(x: 0, y: 0, width: 0.5, height: 1))
			])],
			baseURL: directory
		)
		let plan = try await MixPlan.make(project: project)
		#expect(plan.placements.isEmpty)
		let url = directory.appendingPathComponent("out.mp4")
		let report = try await VideoRenderer(project: project, plan: plan, levels: TrackLevels(interval: 0.01))
			.render(to: url, soundtrack: nil, format: VideoFormat(width: 320, height: 180, fps: 10))
		#expect(report.frames == 15)
		#expect(report.warnings.isEmpty)
		#expect(try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).isEmpty)
		let before = try await frame(of: url, at: 0.2)
		let during = try await frame(of: url, at: 1.0)
		#expect(close(before.rgb(80, 90), background, within: 6))
		#expect(close(during.rgb(80, 90), [0, 200, 0], within: 12))
		#expect(close(during.rgb(240, 90), background, within: 6))
	}

	@Test("A Rec. 709 camera picture keeps its look, and a drawn colour matches it", arguments: [
		[0, 200, 0], [128, 128, 128], [200, 0, 0], [47, 125, 246], [40, 40, 40], [255, 255, 255]
	] as [[UInt8]])
	func cameraColours(stored: [UInt8]) async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let camera = directory.appendingPathComponent("camera.mov")
		try await writeMovie(
			to: camera,
			seconds: 1,
			red: stored[0],
			green: stored[1],
			blue: stored[2],
			transferFunction: kCVImageBufferTransferFunction_ITU_R_709_2
		)
		// What a player shows of the source, as sRGB. The rest of the frame is drawn in that colour.
		let look = try await frame(of: camera, at: 0.5).rgb(32, 18)
		let drawn = RGBAColor(red: Double(look[0]) / 255, green: Double(look[1]) / 255, blue: Double(look[2]) / 255)
		let project = Project(
			tracks: [Track(name: "Camera", kind: .video, clips: [
				Clip(kind: .video, file: "camera.mov", start: 0, rect: FrameRect(x: 0, y: 0, width: 0.5, height: 1))
			])],
			baseURL: directory
		)
		let url = directory.appendingPathComponent("out.mp4")
		_ = try await VideoRenderer(project: project, plan: try await MixPlan.make(project: project), levels: TrackLevels(interval: 0.01))
			.render(to: url, soundtrack: nil, format: VideoFormat(width: 320, height: 180, fps: 10, background: drawn))
		for movie in [camera, url] {
			let track = try #require(try await AVURLAsset(url: movie).loadTracks(withMediaType: .video).first)
			let description = try #require(try await track.load(.formatDescriptions).first)
			let transfer = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
			#expect(transfer as? String == kCMFormatDescriptionTransferFunction_ITU_R_709_2 as String)
		}
		let rendered = try await frame(of: url, at: 0.5)
		#expect(close(rendered.rgb(80, 90), look, within: 4))
		#expect(close(rendered.rgb(240, 90), look, within: 4))
	}

	// MARK: - Sound and picture in step

	@Test("A clip's picture shows the moment its sound plays, wherever the file's tracks start")
	func pictureSpans() {
		// Audio track 0.25 s after the video's, in 0.5: the mix plays file time 0.75 on.
		#expect(VideoRenderer.pictureSpan(start: 2, length: 1.5, fileStart: 0.25 + 0.5, videoStart: 0, videoEnd: 3)
			== VideoRenderer.PictureSpan(start: 2, source: 0.75, length: 1.5))
		// Video track 0.125 s after the audio's: the picture joins 0.125 s into the clip, in step.
		#expect(VideoRenderer.pictureSpan(start: 2, length: 1.5, fileStart: 0, videoStart: 0.125, videoEnd: 3)
			== VideoRenderer.PictureSpan(start: 2.125, source: 0.125, length: 1.375))
		// The picture ends with the video, even when the sound goes on.
		#expect(VideoRenderer.pictureSpan(start: 2, length: 5, fileStart: 1, videoStart: 0, videoEnd: 3)
			== VideoRenderer.PictureSpan(start: 2, source: 1, length: 2))
		#expect(VideoRenderer.pictureSpan(start: 2, length: 1, fileStart: 3, videoStart: 0, videoEnd: 3) == nil)
	}

	@Test("A take whose sound starts after its picture: the frame on screen when the sound starts is the frame filmed with it")
	func lateSound() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		try await writeTake(to: directory.appendingPathComponent("take.mov"), seconds: 2, soundFrom: 0.5)
		let project = Project(
			tracks: [Track(name: "Camera", kind: .video, clips: [
				Clip(kind: .video, file: "take.mov", start: 1, text: "Hello from the take.")
			])],
			policy: Policy(wholeSpeech: true),
			baseURL: directory
		)
		let renderer = MixRenderer(project: project)
		let plan = try await renderer.plan()
		let placement = try #require(plan.placement(track: 0, clip: 0))
		let recorder = TrackLevelRecorder()
		let mixURL = directory.appendingPathComponent("mix.wav")
		_ = try await renderer.render(plan: plan, levels: recorder) { sampleRate, channels in
			try AudioOutput.makeSink(url: mixURL, sampleRate: sampleRate, channelCount: channels)
		}
		// The sound starts 0.5 s into the take, so 1.5 s into the programme.
		let levels = recorder.levels
		#expect(levels.level(track: 0, at: 1.45) == 0)
		#expect(levels.level(track: 0, at: 1.55) > 0.1)
		let url = directory.appendingPathComponent("out.mp4")
		_ = try await VideoRenderer(project: project, plan: plan, levels: levels)
			.render(to: url, soundtrack: mixURL, format: VideoFormat(width: 160, height: 90, fps: 10))
		// Frame 15 (1.5–1.6 s) shows the take's frame 5, filmed 0.5 s in, when the sound starts.
		for (time, take) in [(1.05, 0), (1.55, 5), (2.25, 12)] {
			let grey = try await frame(of: url, at: time).rgb(80, 45)
			#expect(close(grey, Array(repeating: takeGrey(take), count: 3), within: 5), "at \(time) s: \(grey), take frame \(take)")
		}
		#expect(abs(Double(placement.timelineEnd) / plan.sampleRate - 3) < 0.01)
	}

	// MARK: - A silent mix

	@Test("A project whose only clip is silent renders: mastering steps aside and the silent mix is the soundtrack")
	func silentMix() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		try Signals.writeWAV(Signals.silence(seconds: 2), to: directory.appendingPathComponent("silent.wav"))
		let project = Project(
			tracks: [
				Track(name: "Speakers", kind: .speakerMetadata, clips: [Clip(start: 0, text: "Host")]),
				Track(name: "Host", clips: [Clip(file: "silent.wav", start: 0)])
			],
			baseURL: directory
		)
		let renderer = MixRenderer(project: project)
		let plan = try await renderer.plan()
		#expect(plan.placements.count == 1)
		let recorder = TrackLevelRecorder()
		let mixURL = directory.appendingPathComponent("mix.wav")
		_ = try await renderer.render(plan: plan, levels: recorder) { sampleRate, channels in
			try AudioOutput.makeSink(url: mixURL, sampleRate: sampleRate, channelCount: channels, options: AudioOutputOptions(bitDepth: 32))
		}
		// `master` refuses silence; `masterIfAudible` steps aside without creating an output.
		await #expect(throws: TimelineError.self) {
			_ = try await Mastering.master(input: mixURL, settings: Mastering.Settings()) { _, channels in
				MemoryAudioSink(channelCount: channels)
			}
		}
		var sinks = 0
		let mastering = try await Mastering.masterIfAudible(input: mixURL, settings: Mastering.Settings()) { _, channels in
			sinks += 1
			return MemoryAudioSink(channelCount: channels)
		}
		#expect(mastering == nil)
		#expect(sinks == 0)
		// As `timeline render` then does: the silent mix is the soundtrack.
		let url = directory.appendingPathComponent("silent.mp4")
		let report = try await VideoRenderer(project: project, plan: plan, levels: recorder.levels)
			.render(to: url, soundtrack: mixURL, format: VideoFormat(width: 320, height: 180, fps: 10))
		#expect(report.frames == 20)
		#expect(report.warnings.isEmpty)
		#expect(try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).count == 1)
	}

	// MARK: - The output file

	@Test("A render never writes over one of its inputs")
	func inputsAreSafe() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		let camera = directory.appendingPathComponent("camera.mov")
		try await writeMovie(to: camera, seconds: 1, red: 0, green: 200, blue: 0)
		let original = try Data(contentsOf: camera)
		let project = Project(
			tracks: [Track(name: "Camera", kind: .video, clips: [Clip(kind: .video, file: "camera.mov", start: 0)])],
			baseURL: directory
		)
		let renderer = VideoRenderer(project: project, plan: try await MixPlan.make(project: project), levels: TrackLevels(interval: 0.01))
		for target in [camera, directory.appendingPathComponent("./camera.mov")] {
			await #expect(throws: TimelineError.self) {
				_ = try await renderer.render(to: target, soundtrack: nil, format: VideoFormat(width: 160, height: 90, fps: 10))
			}
		}
		#expect(try Data(contentsOf: camera) == original)
	}

	@Test("A render that fails keeps the existing movie and leaves no partial file")
	func failedRender() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		try Signals.writeWAV(Signals.sine(level: -12, seconds: 1), to: directory.appendingPathComponent("a.wav"))
		let project = Project(tracks: [Track(name: "A", clips: [Clip(file: "a.wav", start: 0)])], baseURL: directory)
		let url = directory.appendingPathComponent("episode.mp4")
		let previous = Data("the previous episode".utf8)
		try previous.write(to: url)
		let renderer = VideoRenderer(project: project, plan: try await MixPlan.make(project: project), levels: TrackLevels(interval: 0.01))
		// AAC has no 1 bit/s setting: the writer refuses it when writing starts, after it created its file.
		await #expect(throws: TimelineError.self) {
			_ = try await renderer.render(
				to: url,
				soundtrack: directory.appendingPathComponent("a.wav"),
				format: VideoFormat(width: 160, height: 90, fps: 10),
				audioBitrate: 1
			)
		}
		#expect(try Data(contentsOf: url) == previous)
		#expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == ["a.wav", "episode.mp4"])
	}

	@Test("Cancelling a render stops it and leaves no movie")
	func cancelledRender() async throws {
		let directory = try Signals.temporaryDirectory()
		defer { try? FileManager.default.removeItem(at: directory) }
		// Ten minutes of frames: far longer than the moment before the cancel.
		let project = Project(
			tracks: [Track(name: "Titles", kind: .title, clips: [Clip(kind: .title, start: 0, duration: 600, text: "A long one")])],
			baseURL: directory
		)
		let plan = try await MixPlan.make(project: project)
		let url = directory.appendingPathComponent("long.mp4")
		let render = Task {
			try await VideoRenderer(project: project, plan: plan, levels: TrackLevels(interval: 0.01))
				.render(to: url, soundtrack: nil, format: VideoFormat(width: 320, height: 180, fps: 30))
		}
		try await Task.sleep(nanoseconds: 300_000_000)
		render.cancel()
		let result = await render.result
		#expect(throws: CancellationError.self) { try result.get() }
		#expect(!FileManager.default.fileExists(atPath: url.path))
		#expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
	}
}
