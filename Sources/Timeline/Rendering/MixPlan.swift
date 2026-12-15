import AVFoundation
import CoreMedia
import Foundation

/// Where every clip lands: the timeline resolved against the actual media.
///
/// Times are frames at the render sample rate, so placement is sample-exact.
public struct MixPlan: Sendable {
	/// One clip, placed.
	public struct Placement: Sendable, Equatable {
		public var trackIndex: Int
		public var clipIndex: Int
		/// The media file.
		public var url: URL
		/// First frame on the timeline (track offset included).
		public var timelineStart: Int64
		/// Length on the timeline in frames.
		public var length: Int64
		/// Seconds into the source where playback starts.
		public var sourceStart: Double
		/// Seconds of source media available from `sourceStart` (looped clips repeat it).
		public var sourceAvailable: Double
		/// Clip gain (linear).
		public var gain: Double
		/// Fade-in and fade-out in seconds (zero for protected narration).
		public var fadeIn: Double
		public var fadeOut: Double
		/// Whether the source repeats to fill `length`.
		public var loops: Bool
		/// Narration protected by `whole_speech`: rendered whole, unfaded.
		public var isProtectedNarration: Bool

		/// End frame (exclusive).
		public var timelineEnd: Int64 { timelineStart + length }
	}

	public var sampleRate: Double
	public var channelCount: Int
	public var placements: [Placement]
	/// Frames up to the end of the last clip.
	public var contentFrames: Int64
	/// Extra frames rendered after the last clip (reverb tail).
	public var tailFrames: Int64
	/// Things the planner adjusted, for the user to see.
	public var warnings: [String]

	/// Total frames rendered.
	public var totalFrames: Int64 { contentFrames + tailFrames }
	/// Programme duration in seconds (including any tail).
	public var duration: Double { Double(totalFrames) / sampleRate }

	/// The placement of a clip, if it renders audio.
	public func placement(track: Int, clip: Int) -> Placement? {
		placements.first { $0.trackIndex == track && $0.clipIndex == clip }
	}

	/// Default render sample rate.
	public static let defaultSampleRate = 48000.0
	/// Seconds of reverb tail added when any track uses reverb.
	public static let reverbTail = 2.0

	/// Resolves every audio clip of a project against its media.
	public static func make(
		project: Project,
		resolver: any ClipSourceResolver = FileClipSourceResolver(),
		sampleRate: Double? = nil,
		channelCount: Int? = nil
	) async throws -> MixPlan {
		let rate = sampleRate ?? project.master.sampleRate.map(Double.init) ?? defaultSampleRate
		let channels = channelCount ?? project.master.channels ?? 2
		guard rate >= 8000, rate <= 384_000 else {
			throw TimelineError.invalidArgument("Unsupported sample rate \(rate)")
		}
		guard channels == 1 || channels == 2 else {
			throw TimelineError.invalidArgument("Render channels must be 1 or 2, not \(channels)")
		}
		var placements: [Placement] = []
		var warnings: [String] = []
		var durations: [URL: Double] = [:]
		let wholeSpeech = project.wholeSpeech

		for (trackIndex, track) in project.tracks.enumerated() where track.kind.carriesAudio {
			for (clipIndex, clip) in track.clips.enumerated() where clip.kind.carriesAudio {
				let label = "track \"\(track.name)\" clip \(clipIndex)"
				let url = try await resolver.resolve(clip: clip, clipIndex: clipIndex, track: track, project: project)
				let sourceDuration: Double
				if let known = durations[url] {
					sourceDuration = known
				} else {
					let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
					let audioTracks = try await asset.loadTracks(withMediaType: .audio)
					guard let audioTrack = audioTracks.first else {
						if clip.kind == .video {
							durations[url] = 0
							continue
						}
						throw TimelineError.noAudio(url)
					}
					let range = try await audioTrack.load(.timeRange)
					sourceDuration = range.duration.seconds
					durations[url] = sourceDuration
				}
				guard sourceDuration > 0 else { continue }

				let protected = wholeSpeech && clip.isNarration
				var sourceStart = max(0, clip.sourceStart ?? 0)
				var start = track.offset + clip.start
				var length: Double
				var loops = false
				if protected {
					if sourceStart > 0 {
						warnings.append("\(label): narration kept whole (whole_speech), ignoring in=\(format(sourceStart))")
						sourceStart = 0
					}
					length = sourceDuration
					if let duration = clip.duration, abs(duration - sourceDuration) > 0.01 {
						warnings.append("\(label): narration kept whole (whole_speech): \(format(sourceDuration)) s instead of duration \(format(duration)) s")
					}
					if (clip.fadeIn ?? 0) > 0 || (clip.fadeOut ?? 0) > 0 {
						warnings.append("\(label): narration is never faded (whole_speech); fades ignored")
					}
					if start < 0 {
						warnings.append("\(label): starts before 0 s; narration moved to 0 s instead of cropped")
						start = 0
					}
				} else {
					let available = sourceDuration - sourceStart
					guard available > 0 else {
						warnings.append("\(label): in=\(format(sourceStart)) is past the end of the media; skipped")
						continue
					}
					length = clip.duration ?? available
					if clip.loop == true {
						loops = length > available
					} else if length > available + 0.001 {
						warnings.append("\(label): duration \(format(length)) s is longer than the media (\(format(available)) s); shortened")
						length = available
					}
					if start < 0 {
						// Trim the part before zero.
						sourceStart -= start
						length += start
						start = 0
						guard length > 0 else { continue }
					}
				}

				let startFrame = Int64((start * rate).rounded())
				let lengthFrames = Int64((length * rate).rounded())
				guard lengthFrames > 0 else { continue }
				var fadeIn = protected ? 0 : max(0, clip.fadeIn ?? 0)
				var fadeOut = protected ? 0 : max(0, clip.fadeOut ?? 0)
				if fadeIn + fadeOut > length {
					let scale = length / (fadeIn + fadeOut)
					fadeIn *= scale
					fadeOut *= scale
				}
				placements.append(Placement(
					trackIndex: trackIndex,
					clipIndex: clipIndex,
					url: url,
					timelineStart: startFrame,
					length: lengthFrames,
					sourceStart: sourceStart,
					sourceAvailable: sourceDuration - sourceStart,
					gain: clip.volume.linear,
					fadeIn: fadeIn,
					fadeOut: fadeOut,
					loops: loops,
					isProtectedNarration: protected
				))
			}
		}

		let content = placements.map(\.timelineEnd).max() ?? 0
		let usesReverb = project.tracks.enumerated().contains { index, track in
			track.reverb > 0 && placements.contains { $0.trackIndex == index }
		}
		return MixPlan(
			sampleRate: rate,
			channelCount: channels,
			placements: placements,
			contentFrames: content,
			tailFrames: usesReverb ? Int64(reverbTail * rate) : 0,
			warnings: warnings
		)
	}

	private static func format(_ value: Double) -> String {
		String(format: "%.3f", value)
	}
}
