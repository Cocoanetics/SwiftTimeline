import AVFoundation
import CoreVideo
import Foundation
import VideoToolbox

/// The one instruction of a render: it spans the programme and carries the scene
/// to the compositor.
final class SceneInstruction: NSObject, AVVideoCompositionInstructionProtocol, Sendable {
	let timeRange: CMTimeRange
	let enablePostProcessing = false
	/// Every frame is drawn anew (the bars move), never passed through.
	let containsTweening = true
	let passthroughTrackID = kCMPersistentTrackID_Invalid
	let scene: VideoScene
	/// Composition tracks with video clip pictures.
	let pictureTrackIDs: [CMPersistentTrackID]

	/// The tracks whose frames the compositor needs; `nil` (all) when there are no pictures.
	var requiredSourceTrackIDs: [NSValue]? {
		pictureTrackIDs.isEmpty ? nil : pictureTrackIDs.map { NSNumber(value: $0) }
	}

	init(timeRange: CMTimeRange, scene: VideoScene, pictureTrackIDs: [CMPersistentTrackID]) {
		self.timeRange = timeRange
		self.scene = scene
		self.pictureTrackIDs = pictureTrackIDs
	}
}

/// A custom `AVVideoCompositing` compositor that draws each frame of a
/// ``VideoScene`` with Core Graphics, taking video clip pictures from the
/// composition's source frames.
///
/// It keeps no state: the scene comes with the request's instruction and the
/// output buffer from the request's render context, so requests can run on any queue.
final class SceneCompositor: NSObject, AVVideoCompositing, Sendable {
	let sourcePixelBufferAttributes: [String: any Sendable]? = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
	// The name is AVVideoCompositing's requirement, longer than the identifier limit.
	// swiftlint:disable:next identifier_name
	let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]

	func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

	/// The colour space a buffer is tagged with: Rec. 709, as the video composition asks.
	///
	/// Core Graphics converts the sRGB drawing and the clips' pictures into it. Drawing
	/// sRGB values into a buffer tagged Rec. 709 would brighten the midtones instead.
	private static func colorSpace(of buffer: CVPixelBuffer) -> CGColorSpace {
		guard let attachments = CVBufferCopyAttachments(buffer, .shouldPropagate),
		      let space = CVImageBufferCreateColorSpaceFromAttachments(attachments)?.takeRetainedValue() else {
			return Drawing.colorSpace
		}
		return space
	}

	func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
		guard let instruction = request.videoCompositionInstruction as? SceneInstruction else {
			request.finish(with: TimelineError.readFailed(underlying: "the video composition has an instruction the compositor does not know"))
			return
		}
		guard let buffer = request.renderContext.newPixelBuffer() else {
			request.finish(with: TimelineError.readFailed(underlying: "no pixel buffer for frame \(request.compositionTime.seconds) s"))
			return
		}
		let scene = instruction.scene
		CVPixelBufferLockBaseAddress(buffer, [])
		let width = CVPixelBufferGetWidth(buffer)
		let height = CVPixelBufferGetHeight(buffer)
		guard let context = CGContext(
			data: CVPixelBufferGetBaseAddress(buffer),
			width: width,
			height: height,
			bitsPerComponent: 8,
			bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
			space: Self.colorSpace(of: buffer),
			bitmapInfo: Drawing.bitmapInfo
		) else {
			CVPixelBufferUnlockBaseAddress(buffer, [])
			request.finish(with: TimelineError.readFailed(underlying: "cannot draw into a \(width)×\(height) pixel buffer"))
			return
		}
		if width != scene.format.width || height != scene.format.height {
			context.scaleBy(x: CGFloat(width) / CGFloat(scene.format.width), y: CGFloat(height) / CGFloat(scene.format.height))
		}
		scene.draw(frame: scene.frameIndex(at: request.compositionTime), in: context) { trackID in
			guard let source = request.sourceFrame(byTrackID: trackID) else { return nil }
			var image: CGImage?
			VTCreateCGImageFromCVPixelBuffer(source, options: nil, imageOut: &image)
			return image
		}
		CVPixelBufferUnlockBaseAddress(buffer, [])
		request.finish(withComposedVideoFrame: buffer)
	}
}
