import Foundation
import Timeline
#if ElevenLabs
import ElevenLabs
import TimelineElevenLabs
#endif

/// `timeline mix --generate`: the resolver that generates missing ElevenLabs takes.
enum ElevenLabsGeneration {
	/// The environment variable the API key is read from.
	static let apiKeyVariable = "ELEVENLABS_API_KEY"

	static func resolver(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> any ClipSourceResolver {
		#if ElevenLabs
		let key = environment[apiKeyVariable]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
		guard !key.isEmpty else {
			throw TimelineError.invalidArgument("--generate needs an ElevenLabs API key in \(apiKeyVariable)")
		}
		return ElevenLabsClipSourceResolver(client: ElevenLabsClient(apiKey: key))
		#else
		throw TimelineError.invalidArgument("--generate needs a timeline built with the ElevenLabs trait: swift build --traits ElevenLabs")
		#endif
	}
}
