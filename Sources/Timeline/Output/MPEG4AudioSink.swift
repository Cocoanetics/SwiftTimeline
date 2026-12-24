import AVFoundation
import CoreMedia
import Foundation

/// Writes AAC in an MPEG-4 audio file (`.m4a`) with `AVAssetWriter`.
///
/// Chapters become a QuickTime text track referenced from the audio track as
/// its chapter list (what Apple Podcasts, Music and QuickTime read); the cover
/// and tags go into the iTunes metadata (`ilst`).
final class MPEG4AudioSink: AudioSink {
	private let url: URL
	let pending: PendingFile
	private let writer: AVAssetWriter
	let audioInput: AVAssetWriterInput
	private let formatDescription: CMAudioFormatDescription
	private let sampleRate: Double
	private let channelCount: Int
	private var framesWritten: Int64 = 0
	private var chapterInput: AVAssetWriterInput?
	/// Chapter samples not yet appended. They are fed alongside the audio: the
	/// writer interleaves tracks and stalls a track that runs far ahead of the others.
	private var pendingChapters: [ChapterMarker] = []

	init(url: URL, sampleRate: Double, channelCount: Int, bitrate: Int?, metadata: OutputMetadata) throws {
		self.url = url
		self.sampleRate = sampleRate
		self.channelCount = channelCount
		pending = try PendingFile(replacing: url)
		do {
			writer = try AVAssetWriter(outputURL: pending.url, fileType: .m4a)
			writer.shouldOptimizeForNetworkUse = true
		} catch {
			throw TimelineError.writeFailed(url, underlying: error.localizedDescription)
		}
		let settings: [String: Any] = [
			AVFormatIDKey: kAudioFormatMPEG4AAC,
			AVSampleRateKey: sampleRate,
			AVNumberOfChannelsKey: channelCount,
			AVEncoderBitRateKey: bitrate ?? (channelCount == 1 ? 96000 : 160_000)
		]
		guard writer.canApply(outputSettings: settings, forMediaType: .audio) else {
			throw TimelineError.encoderUnavailable("AAC cannot encode \(channelCount) channel(s) at \(Int(sampleRate)) Hz and this bitrate")
		}
		audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
		audioInput.expectsMediaDataInRealTime = false
		Self.tagLanguage(audioInput, metadata.metadata?.language)
		writer.add(audioInput)
		formatDescription = try PCMSampleBuffer.formatDescription(sampleRate: sampleRate, channelCount: channelCount, url: url)

		writer.metadata = Self.metadataItems(metadata)

		var chapterInput: AVAssetWriterInput?
		if !metadata.chapters.isEmpty {
			let textDescription = try Self.textFormatDescription()
			let input = AVAssetWriterInput(mediaType: .text, outputSettings: nil, sourceFormatHint: textDescription)
			input.expectsMediaDataInRealTime = false
			Self.tagLanguage(input, metadata.metadata?.language)
			guard writer.canAdd(input) else {
				throw TimelineError.writeFailed(url, underlying: "the M4A writer refused the chapter track")
			}
			writer.add(input)
			audioInput.addTrackAssociation(withTrackOf: input, type: AVAssetTrack.AssociationType.chapterList.rawValue)
			chapterInput = input
		}

		self.chapterInput = chapterInput
		// A chapter track has no gaps: the first chapter covers the start, and each
		// one runs until the next.
		pendingChapters = metadata.chapters.enumerated().map { index, chapter in
			var marker = chapter
			if index == 0 {
				marker.start = 0
			}
			if index + 1 < metadata.chapters.count {
				marker.end = metadata.chapters[index + 1].start
			}
			return marker
		}
	}

	/// Starts the writer before its first use. That may block, so it is left to
	/// ``write(_:)`` and ``finish()``, which run on a queue of their own; the caller
	/// creates the sink on whatever thread it is on.
	private func startIfNeeded() throws {
		guard writer.status == .unknown else { return }
		guard writer.startWriting() else {
			throw TimelineError.writeFailed(url, underlying: writer.error.map { TimelineError.describe($0) } ?? "cannot start writing")
		}
		writer.startSession(atSourceTime: .zero)
	}

	func write(_ chunk: AudioChunk) throws {
		let frames = chunk.frameCount
		guard frames > 0 else { return }
		try startIfNeeded()
		let sampleBuffer = try PCMSampleBuffer.make(chunk, format: formatDescription, at: framesWritten, sampleRate: sampleRate, url: url)
		try waitUntilReady(audioInput)
		guard audioInput.append(sampleBuffer) else {
			throw TimelineError.writeFailed(url, underlying: writer.error.map { TimelineError.describe($0) } ?? "the AAC encoder rejected audio")
		}
		framesWritten += Int64(frames)
		try appendChapters(waiting: false)
	}

	func finish() async throws {
		// Starting the writer, when there was no audio, and waiting for the chapter
		// input block: on a queue of its own (``BlockingWork``).
		try await BlockingWork.run("m4a") { _ in
			try self.startIfNeeded()
			self.audioInput.markAsFinished()
			try self.appendChapters(waiting: true)
		}
		writer.endSession(atSourceTime: CMTime(value: framesWritten, timescale: CMTimeScale(sampleRate)))
		await writer.finishWriting()
		if writer.status != .completed {
			throw TimelineError.writeFailed(url, underlying: writer.error.map { TimelineError.describe($0) } ?? "the writer did not complete")
		}
		try pending.commit()
	}

	func cancel() async {
		// Waits until the writer has stopped: on a queue of its own (``BlockingWork``).
		try? await BlockingWork.run("m4a") { _ in
			self.writer.cancelWriting()
		}
		pending.discard()
	}

	/// Appends pending chapter samples. Without `waiting`, stops at the first one
	/// the writer is not ready for; it is retried after the next audio.
	///
	/// Chapters are sparse, so the writer's interleaving holds the audio back until
	/// the chapter track has data past the audio's time: they are fed as soon as the
	/// chapter input accepts them, also while the audio waits (``waitUntilReady(_:)``).
	private func appendChapters(waiting: Bool) throws {
		guard let chapterInput else { return }
		while let marker = pendingChapters.first {
			if !chapterInput.isReadyForMoreMediaData {
				guard waiting else { return }
				try waitUntilReady(chapterInput)
			}
			let sample = try Self.chapterSample(marker, description: chapterInput.sourceFormatHint)
			guard chapterInput.append(sample) else {
				throw TimelineError.writeFailed(url, underlying: writer.error.map { TimelineError.describe($0) } ?? "cannot append a chapter")
			}
			pendingChapters.removeFirst()
			if pendingChapters.isEmpty {
				// An open input with no data ahead holds the interleaving back.
				chapterInput.markAsFinished()
			}
		}
	}

	/// Sleeps until `input` takes more data. This blocks the thread, which is why
	/// the mix and mastering write from a queue of their own, and ``finish()``
	/// waits on one. Stops with `CancellationError` once the task is cancelled.
	func waitUntilReady(_ input: AVAssetWriterInput) throws {
		let deadline = Date().addingTimeInterval(60)
		while !input.isReadyForMoreMediaData {
			try BlockingWork.current?.check()
			if writer.status == .failed || writer.status == .cancelled {
				throw TimelineError.writeFailed(url, underlying: writer.error.map { TimelineError.describe($0) } ?? "the writer stopped")
			}
			if Date() > deadline {
				throw TimelineError.writeFailed(url, underlying: "the writer stopped accepting \(input.mediaType.rawValue) data")
			}
			if input !== chapterInput {
				try appendChapters(waiting: false)
			}
			Thread.sleep(forTimeInterval: 0.001)
		}
	}

	// MARK: - Metadata

	/// Sets a track's language from a BCP 47 tag (ISO 639-2/T for the classic field).
	static func tagLanguage(_ input: AVAssetWriterInput, _ language: String?) {
		guard let language, !language.isEmpty else { return }
		input.extendedLanguageTag = language
		if let alpha3 = Locale.Language(identifier: language).languageCode?.identifier(.alpha3) {
			input.languageCode = alpha3
		}
	}

	static func metadataItems(_ metadata: OutputMetadata) -> [AVMetadataItem] {
		var items: [AVMetadataItem] = []
		func text(_ identifier: AVMetadataIdentifier, _ value: String?) {
			guard let value, !value.isEmpty else { return }
			let item = AVMutableMetadataItem()
			item.identifier = identifier
			item.value = value as NSString
			item.dataType = kCMMetadataBaseDataType_UTF8 as String
			items.append(item)
		}
		text(.iTunesMetadataSongName, metadata.metadata?.title)
		text(.iTunesMetadataArtist, metadata.metadata?.artist)
		text(.iTunesMetadataAlbum, metadata.metadata?.album)
		text(.iTunesMetadataUserGenre, metadata.metadata?.genre)
		text(.iTunesMetadataReleaseDate, metadata.metadata?.year)
		text(.iTunesMetadataUserComment, metadata.metadata?.comment)
		if let cover = metadata.cover {
			let item = AVMutableMetadataItem()
			item.identifier = .iTunesMetadataCoverArt
			item.value = cover as NSData
			item.dataType = (OutputMetadata.imageMIMEType(cover) == "image/png" ? kCMMetadataBaseDataType_PNG : kCMMetadataBaseDataType_JPEG) as String
			items.append(item)
		}
		return items
	}

	// MARK: - Chapter track

	/// A 3GPP timed-text (`tx3g`) format description for chapter titles — the text
	/// format MPEG-4 files carry.
	///
	/// It is built from the sample-entry bytes (3GPP TS 26.245 §5.16): the muxer
	/// rejects descriptions assembled from extension dictionaries ("Media format -
	/// invalid parameter").
	static func textFormatDescription() throws -> CMFormatDescription {
		let font = Array("Sans-Serif".utf8)
		let fontTableSize = 4 + 4 + 2 + 2 + 1 + font.count
		var entry = ByteWriter(bigEndian: true)
		entry.uint32(UInt32(46 + fontTableSize))
		entry.ascii("tx3g")
		entry.bytes([0, 0, 0, 0, 0, 0])
		entry.uint16(1)
		// Display flags, horizontal (centre) and vertical (bottom) justification,
		// transparent background.
		entry.uint32(0)
		entry.bytes([1, 0xFF])
		entry.bytes([0, 0, 0, 0])
		// Default text box (top, left, bottom, right).
		entry.bytes([0, 0, 0, 0, 0, 0, 0, 0])
		// Default style: chars 0…0, font 1, plain, 12 pt, opaque white.
		entry.uint16(0)
		entry.uint16(0)
		entry.uint16(1)
		entry.bytes([0, 12, 255, 255, 255, 255])
		// Font table with one entry.
		entry.uint32(UInt32(fontTableSize))
		entry.ascii("ftab")
		entry.uint16(1)
		entry.uint16(1)
		entry.uint8(UInt8(font.count))
		entry.bytes(font)

		var description: CMFormatDescription?
		let status = entry.data.withUnsafeBufferPointer { bytes in
			CMTextFormatDescriptionCreateFromBigEndianTextDescriptionData(
				allocator: kCFAllocatorDefault,
				bigEndianTextDescriptionData: bytes.baseAddress!,
				size: bytes.count,
				flavor: nil,
				mediaType: kCMMediaType_Text,
				formatDescriptionOut: &description
			)
		}
		guard status == noErr, let description else {
			throw TimelineError.writeFailed(URL(fileURLWithPath: "/"), underlying: "cannot describe the chapter track (\(status))")
		}
		return description
	}

	/// One chapter title as a `tx3g` sample: a 16-bit big-endian length and the UTF-8 text.
	static func chapterSample(_ marker: ChapterMarker, description: CMFormatDescription?) throws -> CMSampleBuffer {
		let text = Array(marker.title.utf8.prefix(Int(UInt16.max)))
		let bytes: [UInt8] = [UInt8(text.count >> 8), UInt8(text.count & 0xFF)] + text

		var blockBuffer: CMBlockBuffer?
		var status = CMBlockBufferCreateWithMemoryBlock(
			allocator: kCFAllocatorDefault,
			memoryBlock: nil,
			blockLength: bytes.count,
			blockAllocator: kCFAllocatorDefault,
			customBlockSource: nil,
			offsetToData: 0,
			dataLength: bytes.count,
			flags: 0,
			blockBufferOut: &blockBuffer
		)
		guard status == noErr, let blockBuffer else {
			throw TimelineError.writeFailed(URL(fileURLWithPath: "/"), underlying: "cannot allocate a chapter sample (\(status))")
		}
		status = bytes.withUnsafeBytes { raw in
			CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: bytes.count)
		}
		let start = CMTime(seconds: marker.start, preferredTimescale: 1000)
		let duration = CMTime(seconds: max(marker.end - marker.start, 0.001), preferredTimescale: 1000)
		var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: start, decodeTimeStamp: .invalid)
		var size = bytes.count
		var sampleBuffer: CMSampleBuffer?
		status = CMSampleBufferCreate(
			allocator: kCFAllocatorDefault,
			dataBuffer: blockBuffer,
			dataReady: true,
			makeDataReadyCallback: nil,
			refcon: nil,
			formatDescription: description,
			sampleCount: 1,
			sampleTimingEntryCount: 1,
			sampleTimingArray: &timing,
			sampleSizeEntryCount: 1,
			sampleSizeArray: &size,
			sampleBufferOut: &sampleBuffer
		)
		guard status == noErr, let sampleBuffer else {
			throw TimelineError.writeFailed(URL(fileURLWithPath: "/"), underlying: "cannot create a chapter sample (\(status))")
		}
		return sampleBuffer
	}
}
