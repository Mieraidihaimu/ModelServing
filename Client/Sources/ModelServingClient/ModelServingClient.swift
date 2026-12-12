import Foundation

/// Uses the local daemon on macOS and embedded inference on iPhone.
public struct ModelServingClient: Sendable {
    public struct Message: Codable, Sendable {
        public let role: String
        public let content: String
        public init(_ role: String, _ content: String) {
            self.role = role
            self.content = content
        }
    }

    public struct ServerError: LocalizedError, Sendable {
        public let status: Int
        public let message: String
        public var errorDescription: String? { message }
    }

    public struct PhonemeEvidence: Decodable, Sendable {
        /// HuPER log probabilities in frame order. Scores are indexed by token ID.
        public let rows: [[Float]]
        public let tokens: [String: Int]
        public let blankTokens: Set<Int>

        enum CodingKeys: String, CodingKey {
            case rows, tokens
            case blankTokens = "blank_tokens"
        }

        init(rows: [[Float]], tokens: [String: Int], blankTokens: Set<Int>) {
            self.rows = rows
            self.tokens = tokens
            self.blankTokens = blankTokens
        }
    }

    static let audioExtensions = ["wav", "m4a", "mp3", "mp4", "aac", "flac", "aiff", "caf"]

    /// Recognizes phonemes from mono Float32 samples at the recording's original sample rate.
    public func phonemes(samples: [Float], sampleRate: Double) async throws -> PhonemeEvidence {
        let audio = try Self.phonemeWave(samples, sampleRate: sampleRate)
        return try await phonemes(audio)
    }

    static func phonemeWave(_ samples: [Float], sampleRate: Double) throws -> Data {
        guard let rate = UInt32(exactly: sampleRate), (1...192_000).contains(rate),
              !samples.isEmpty, samples.count <= Int(rate) * 30, samples.allSatisfy(\.isFinite) else {
            throw ServerError(status: 400, message: "Provide up to 30 seconds of finite mono samples at a whole sample rate up to 192 kHz.")
        }
        let size = UInt32(samples.count * MemoryLayout<Float>.size)
        var wave = Data(capacity: 58 + Int(size))
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { wave.append(contentsOf: $0) }
        }
        wave.append(contentsOf: "RIFF".utf8)
        append(size + 50)
        wave.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(18))
        append(UInt16(3)) // IEEE Float32, mono
        append(UInt16(1))
        append(rate)
        append(rate * 4)
        append(UInt16(4))
        append(UInt16(32))
        append(UInt16(0)) // No extension data
        wave.append(contentsOf: "fact".utf8)
        append(UInt32(4))
        append(UInt32(samples.count))
        wave.append(contentsOf: "data".utf8)
        append(size)
        // Apple targets use little-endian Float32.
        samples.withUnsafeBytes { wave.append(contentsOf: $0) }
        return wave
    }

    #if os(iOS)
    let store: ModelStore

    /// Supply an App Group subdirectory to share installed weights across your own apps.
    public init(modelsDirectory: URL = URL.applicationSupportDirectory.appending(path: "ModelServing")) {
        store = ModelStore(root: modelsDirectory)
    }
    #else
    private let base: URL
    private let token: String?
    private let session: URLSession

    public init(port: UInt16 = 11435, token: String? = nil) {
        base = URL(string: "http://127.0.0.1:\(port)/v1/")!
        self.token = token
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 320
        session = URLSession(configuration: config)
    }

    private struct Failure: Decodable {
        struct Details: Decodable {
            let message: String
            let code: Int?
        }
        let error: Details
    }

    private func request(_ endpoint: String, body: Data, type: String = "application/json") -> URLRequest {
        var request = URLRequest(url: base.appending(path: endpoint))
        request.httpMethod = "POST"
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.httpBody = body
        return request
    }

    private func post(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let failure = try? JSONDecoder().decode(Failure.self, from: data)
            throw ServerError(status: status, message: failure?.error.message ?? "ModelServing HTTP \(status)")
        }
        return data
    }

    // The daemon sends one JSON object per SSE data line. Require a
    // terminal event so truncated responses never look successful.
    private struct Event: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable { let content: String? }
            let delta: Delta
        }
        let choices: [Choice]?
        let type, delta: String?
        let audio: Data?
        let error: Failure.Details?
    }

    private func events(
        _ request: URLRequest, done: String, isolation: isolated (any Actor)?,
        receive: (Event) async throws -> Void
    ) async throws {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let decoder = JSONDecoder()
        guard status == 200, http?.mimeType == "text/event-stream" else {
            var data = Data()
            for try await byte in bytes.prefix(8192) { data.append(byte) }
            let failure = try? decoder.decode(Failure.self, from: data)
            throw ServerError(status: status, message: failure?.error.message ?? "Expected an event stream (HTTP \(status)).")
        }
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data: ") else { continue }
            let payload = line.dropFirst(6)
            if done == "[DONE]" && payload == done { return }
            let event = try decoder.decode(Event.self, from: Data(payload.utf8))
            if let error = event.error {
                throw ServerError(status: error.code ?? status, message: error.message)
            }
            if event.type == done { return }
            try await receive(event)
        }
        try Task.checkCancellation()
        throw ServerError(status: status, message: "Stream ended before completion.")
    }

    private func chatRequest(_ messages: [Message], _ maxTokens: Int?, stream: Bool) throws -> URLRequest {
        struct Input: Encodable {
            let stream: Bool
            let model = "apple-foundation"
            let messages: [Message]
            let max_tokens: Int?
        }
        let body = try JSONEncoder().encode(Input(stream: stream, messages: messages, max_tokens: maxTokens))
        return request("chat/completions", body: body)
    }

    public func chat(_ messages: [Message], maxTokens: Int? = nil) async throws -> String {
        struct Output: Decodable {
            struct Choice: Decodable { let message: Message }
            let choices: [Choice]
        }
        let response = try await post(chatRequest(messages, maxTokens, stream: false))
        guard let first = try JSONDecoder().decode(Output.self, from: response).choices.first else {
            throw ServerError(status: 200, message: "No chat completion returned.")
        }
        return first.message.content
    }

    /// Delivers only newly generated text, in order.
    public func streamChat(
        _ messages: [Message], maxTokens: Int? = nil, isolation: isolated (any Actor)? = #isolation,
        onDelta: (String) async throws -> Void
    ) async throws {
        try await events(chatRequest(messages, maxTokens, stream: true), done: "[DONE]", isolation: isolation) { event in
            guard let choice = event.choices?.first else { throw URLError(.cannotParseResponse) }
            if let text = choice.delta.content { try await onDelta(text) }
        }
    }

    private func speechRequest(_ text: String, _ voice: String, _ speed: Double, stream: Bool,
                               detailed: Bool = false) throws -> URLRequest {
        struct Input: Encodable {
            let model = "kokoro"
            let response_format: String
            let stream_format: String?
            let input, voice: String
            let speed: Double
        }
        let body = try JSONEncoder().encode(Input(
            response_format: stream ? "pcm" : detailed ? "verbose_json" : "wav", stream_format: stream ? "sse" : nil,
            input: text, voice: voice, speed: speed
        ))
        return request("audio/speech", body: body)
    }

    /// Returns a mono 24 kHz WAV including the RIFF header.
    public func speech(_ text: String, voice: String = "af_heart", speed: Double = 1) async throws -> Data {
        try await post(speechRequest(text, voice, speed, stream: false))
    }

    /// Synthesizes a WAV and Kokoro's word timings in one buffered call.
    public func speechDetailed(_ text: String, voice: String = "af_heart", speed: Double = 1) async throws -> DetailedSpeech {
        let response = try await post(speechRequest(text, voice, speed, stream: false, detailed: true))
        return try JSONDecoder().decode(DetailedSpeech.self, from: response)
    }

    /// Delivers headerless 24 kHz mono signed 16-bit little-endian PCM.
    public func streamSpeech(
        _ text: String, voice: String = "af_heart", speed: Double = 1, isolation: isolated (any Actor)? = #isolation,
        onAudio: (Data) async throws -> Void
    ) async throws {
        let request = try speechRequest(text, voice, speed, stream: true)
        try await events(request, done: "speech.audio.done", isolation: isolation) { event in
            guard event.type == "speech.audio.delta", let audio = event.audio, audio.count.isMultiple(of: 2) else {
                throw URLError(.cannotParseResponse)
            }
            try await onAudio(audio)
        }
    }

    private func audioRequest(_ audio: Data, fileExtension: String, endpoint: String, model: String,
                              language: String? = nil, stream: Bool = false, detailed: Bool = false) throws -> URLRequest {
        guard Self.audioExtensions.contains(fileExtension.lowercased()),
              language?.rangeOfCharacter(from: .newlines) == nil else {
            throw ServerError(status: 400, message: "Invalid extension or language.")
        }
        let boundary = UUID().uuidString
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model", model)
        if stream { field("stream", "true") }
        if detailed { field("response_format", "verbose_json") }
        if let language { field("language", language) }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.\(fileExtension)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(audio)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return request(endpoint, body: body, type: "multipart/form-data; boundary=\(boundary)")
    }

    /// Recognizes phonemes from an encoded recording up to 30 seconds and 25 MiB.
    public func phonemes(_ audio: Data, fileExtension: String = "wav") async throws -> PhonemeEvidence {
        guard !audio.isEmpty, audio.count <= 25 << 20 else {
            throw ServerError(status: 400, message: "Choose a supported recording up to 25 MiB.")
        }
        let request = try audioRequest(audio, fileExtension: fileExtension, endpoint: "audio/phonemes", model: "huper")
        let response = try await post(request)
        return try JSONDecoder().decode(PhonemeEvidence.self, from: response)
    }

    public func transcribe(_ audio: Data, fileExtension: String = "wav", language: String? = nil) async throws -> String {
        struct Output: Decodable { let text: String }
        let request = try audioRequest(audio, fileExtension: fileExtension, endpoint: "audio/transcriptions",
                                       model: "whisper-1", language: language)
        let response = try await post(request)
        return try JSONDecoder().decode(Output.self, from: response).text
    }

    /// Transcribes with segment and word times measured from the beginning of the recording.
    public func transcribeDetailed(_ audio: Data, fileExtension: String = "wav", language: String? = nil) async throws -> DetailedTranscription {
        let request = try audioRequest(audio, fileExtension: fileExtension, endpoint: "audio/transcriptions",
                                       model: "whisper-1", language: language, detailed: true)
        let response = try await post(request)
        return try JSONDecoder().decode(DetailedTranscription.self, from: response)
    }

    /// Uploads the file once, then delivers committed transcript segments.
    public func streamTranscription(
        _ audio: Data, fileExtension: String = "wav", language: String? = nil, isolation: isolated (any Actor)? = #isolation,
        onDelta: (String) async throws -> Void
    ) async throws {
        let request = try audioRequest(audio, fileExtension: fileExtension, endpoint: "audio/transcriptions",
                                       model: "whisper-1", language: language, stream: true)
        try await events(request, done: "transcript.text.done", isolation: isolation) { event in
            guard event.type == "transcript.text.delta", let text = event.delta else {
                throw URLError(.cannotParseResponse)
            }
            try await onDelta(text)
        }
    }
    #endif
}
