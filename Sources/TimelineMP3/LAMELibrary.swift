import Foundation
import Timeline

/// LAME (`libmp3lame`), loaded at run time.
///
/// LAME is LGPL-licensed. SwiftTimeline neither ships nor links it: this type
/// opens the user's installed copy with `dlopen` (`brew install lame`), so the
/// package builds without it and the LGPL's dynamic-linking terms are met
/// trivially — users can replace the library at will. Set
/// `TIMELINE_LAME_LIBRARY` to a dylib path to pick a specific build.
final class LAMELibrary {
	typealias Handle = OpaquePointer

	typealias InitFunction = @convention(c) () -> Handle?
	typealias SetIntFunction = @convention(c) (Handle?, Int32) -> Int32
	typealias HandleFunction = @convention(c) (Handle?) -> Int32
	typealias EncodeFloatFunction = @convention(c) (
		Handle?,
		UnsafePointer<Float>?,
		UnsafePointer<Float>?,
		Int32,
		UnsafeMutablePointer<UInt8>?,
		Int32
	) -> Int32
	typealias FlushFunction = @convention(c) (Handle?, UnsafeMutablePointer<UInt8>?, Int32) -> Int32
	typealias VersionFunction = @convention(c) () -> UnsafePointer<CChar>?

	/// Where the library is looked for, in order (after `TIMELINE_LAME_LIBRARY`).
	static let searchPaths = [
		"libmp3lame.0.dylib",
		"/opt/homebrew/lib/libmp3lame.0.dylib",
		"/opt/homebrew/opt/lame/lib/libmp3lame.0.dylib",
		"/usr/local/lib/libmp3lame.0.dylib",
		"/usr/local/opt/lame/lib/libmp3lame.0.dylib",
		"/opt/local/lib/libmp3lame.0.dylib"
	]

	private let library: UnsafeMutableRawPointer
	let path: String

	let initialize: InitFunction
	let setInSampleRate: SetIntFunction
	let setOutSampleRate: SetIntFunction
	let setChannelCount: SetIntFunction
	let setMode: SetIntFunction
	let setBitrate: SetIntFunction
	let setVBR: SetIntFunction
	let setQuality: SetIntFunction
	let setWriteVBRTag: SetIntFunction
	let initParameters: HandleFunction
	let encodeFloat: EncodeFloatFunction
	let flush: FlushFunction
	let close: HandleFunction
	let version: VersionFunction

	/// Opens LAME or throws ``TimelineError/encoderUnavailable(_:)`` explaining how to install it.
	init() throws {
		var candidates = Self.searchPaths
		if let custom = ProcessInfo.processInfo.environment["TIMELINE_LAME_LIBRARY"], !custom.isEmpty {
			candidates.insert(custom, at: 0)
		}
		var opened: (UnsafeMutableRawPointer, String)?
		for candidate in candidates {
			if let handle = dlopen(candidate, RTLD_NOW | RTLD_LOCAL) {
				opened = (handle, candidate)
				break
			}
		}
		guard let (handle, path) = opened else {
			throw TimelineError.encoderUnavailable(
				"MP3 needs LAME (libmp3lame), which is not installed. Install it with `brew install lame`, " +
					"or set TIMELINE_LAME_LIBRARY to the path of libmp3lame.dylib."
			)
		}
		library = handle
		self.path = path

		func symbol<T>(_ name: String, as type: T.Type) throws -> T {
			guard let pointer = dlsym(handle, name) else {
				dlclose(handle)
				throw TimelineError.encoderUnavailable("\(path) is not a usable LAME library (no \(name))")
			}
			return unsafeBitCast(pointer, to: type)
		}
		initialize = try symbol("lame_init", as: InitFunction.self)
		setInSampleRate = try symbol("lame_set_in_samplerate", as: SetIntFunction.self)
		setOutSampleRate = try symbol("lame_set_out_samplerate", as: SetIntFunction.self)
		setChannelCount = try symbol("lame_set_num_channels", as: SetIntFunction.self)
		setMode = try symbol("lame_set_mode", as: SetIntFunction.self)
		setBitrate = try symbol("lame_set_brate", as: SetIntFunction.self)
		setVBR = try symbol("lame_set_VBR", as: SetIntFunction.self)
		setQuality = try symbol("lame_set_quality", as: SetIntFunction.self)
		setWriteVBRTag = try symbol("lame_set_bWriteVbrTag", as: SetIntFunction.self)
		initParameters = try symbol("lame_init_params", as: HandleFunction.self)
		encodeFloat = try symbol("lame_encode_buffer_ieee_float", as: EncodeFloatFunction.self)
		flush = try symbol("lame_encode_flush", as: FlushFunction.self)
		close = try symbol("lame_close", as: HandleFunction.self)
		version = try symbol("get_lame_version", as: VersionFunction.self)
	}

	deinit {
		dlclose(library)
	}

	/// LAME's version string, e.g. `3.100`.
	var versionString: String {
		version().map { String(cString: $0) } ?? "unknown"
	}

	// MPEG_mode and vbr_mode values from lame.h.
	static let modeJointStereo: Int32 = 1
	static let modeMono: Int32 = 3
	static let vbrOff: Int32 = 0
}
