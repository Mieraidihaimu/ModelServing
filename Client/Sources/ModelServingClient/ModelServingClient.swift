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

    private func speechRequest(_ text: String, _ voice: String, _ speed: Double, stream: Bool) throws -> URLRequest {
        struct Input: Encodable {
            let model = "kokoro"
            let response_format: String
            let stream_format: String?
            let input, voice: String
            let speed: Double
        }
        let body = try JSONEncoder().encode(Input(
            response_format: stream ? "pcm" : "wav", stream_format: stream ? "sse" : nil,
            input: text, voice: voice, speed: speed
        ))
        return request("audio/speech", body: body)
    }

    /// Returns a mono 24 kHz WAV including the RIFF header.
    public func speech(_ text: String, voice: String = "af_heart", speed: Double = 1) async throws -> Data {
        try await post(speechRequest(text, voice, speed, stream: false))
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

    private func transcriptionRequest(_ audio: Data, _ fileExtension: String, _ language: String?, stream: Bool) throws -> URLRequest {
        guard ["wav", "m4a", "mp3", "mp4", "aac", "flac", "aiff", "caf"].contains(fileExtension.lowercased()),
              language?.rangeOfCharacter(from: .newlines) == nil else {
            throw ServerError(status: 400, message: "Invalid extension or language.")
        }
        let boundary = UUID().uuidString
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model", "whisper-1")
        if stream { field("stream", "true") }
        if let language { field("language", language) }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.\(fileExtension)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(audio)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return request("audio/transcriptions", body: body, type: "multipart/form-data; boundary=\(boundary)")
    }

    public func transcribe(_ audio: Data, fileExtension: String = "wav", language: String? = nil) async throws -> String {
        struct Output: Decodable { let text: String }
        let response = try await post(transcriptionRequest(audio, fileExtension, language, stream: false))
        return try JSONDecoder().decode(Output.self, from: response).text
    }

    /// Uploads the file once, then delivers committed transcript segments.
    public func streamTranscription(
        _ audio: Data, fileExtension: String = "wav", language: String? = nil, isolation: isolated (any Actor)? = #isolation,
        onDelta: (String) async throws -> Void
    ) async throws {
        let request = try transcriptionRequest(audio, fileExtension, language, stream: true)
        try await events(request, done: "transcript.text.done", isolation: isolation) { event in
            guard event.type == "transcript.text.delta", let text = event.delta else {
                throw URLError(.cannotParseResponse)
            }
            try await onDelta(text)
        }
    }
    #endif
}
