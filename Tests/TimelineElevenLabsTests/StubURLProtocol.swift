#if ElevenLabs
import ElevenLabs
import Foundation

/// A request as the stub received it, with the body read from the stream.
struct RecordedRequest: Sendable {
	let url: URL
	let headers: [String: String]
	let body: Data

	var jsonBody: [String: Any] {
		(try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
	}
}

/// Answers every request to its own host (`stub-<uuid>.test`) with one canned
/// JSON body, or never, and records the requests. No request leaves the process.
final class StubServer: @unchecked Sendable {
	let host = "stub-\(UUID().uuidString.lowercased()).test"
	/// Has an element for every request, as it arrives.
	let arrivals: AsyncStream<Void>
	private let arrival: AsyncStream<Void>.Continuation
	private let body: Data?
	private let lock = NSLock()
	private var recorded: [RecordedRequest] = []

	/// - Parameter json: the answer; `nil` leaves every request waiting for one.
	init(json: [String: Any]?) throws {
		body = try json.map { try JSONSerialization.data(withJSONObject: $0) }
		(arrivals, arrival) = AsyncStream.makeStream()
		StubURLProtocol.register(self)
	}

	var requests: [RecordedRequest] {
		lock.withLock { recorded }
	}

	/// A client whose requests all go to this stub, without retries.
	func client() -> ElevenLabsClient {
		let configuration = URLSessionConfiguration.ephemeral
		configuration.protocolClasses = [StubURLProtocol.self]
		return ElevenLabsClient(
			apiKey: "test-key",
			baseURL: URL(string: "https://\(host)")!,
			session: URLSession(configuration: configuration),
			retryPolicy: RetryPolicy(maxRetries: 0, baseDelay: .zero, maxDelay: .zero)
		)
	}

	fileprivate func respond(to request: RecordedRequest) -> Data? {
		lock.withLock { recorded.append(request) }
		arrival.yield()
		return body
	}
}

/// The stub servers by host. All access goes through `lock`.
private final class StubRegistry: @unchecked Sendable {
	private let lock = NSLock()
	private var servers: [String: StubServer] = [:]

	func register(_ server: StubServer) {
		lock.withLock { servers[server.host] = server }
	}

	func server(for host: String) -> StubServer? {
		lock.withLock { servers[host] }
	}
}

final class StubURLProtocol: URLProtocol {
	private static let registry = StubRegistry()

	static func register(_ server: StubServer) {
		registry.register(server)
	}

	override static func canInit(with request: URLRequest) -> Bool {
		request.url?.host?.hasSuffix(".test") == true
	}

	override static func canonicalRequest(for request: URLRequest) -> URLRequest {
		request
	}

	override func startLoading() {
		guard let url = request.url, let host = url.host, let server = Self.registry.server(for: host),
		      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]) else {
			client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
			return
		}
		let recorded = RecordedRequest(url: url, headers: request.allHTTPHeaderFields ?? [:], body: request.httpBody ?? Self.read(request.httpBodyStream))
		guard let body = server.respond(to: recorded) else { return }
		client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
		client?.urlProtocol(self, didLoad: body)
		client?.urlProtocolDidFinishLoading(self)
	}

	override func stopLoading() {}

	private static func read(_ stream: InputStream?) -> Data {
		guard let stream else { return Data() }
		var data = Data()
		var buffer = [UInt8](repeating: 0, count: 16_384)
		stream.open()
		defer { stream.close() }
		while stream.hasBytesAvailable {
			let count = stream.read(&buffer, maxLength: buffer.count)
			guard count > 0 else { break }
			data.append(buffer, count: count)
		}
		return data
	}
}
#endif
