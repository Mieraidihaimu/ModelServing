import Foundation

/// A stateless client for native macOS apps. Share one instance across tasks.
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

    private func post(_ endpoint: String, body: Data, type: String = "application/json") async throws -> Data {
        struct Failure: Decodable {
            struct Details: Decodable { let message: String }
            let error: Details
        }
        var request = URLRequest(url: base.appending(path: endpoint))
        request.httpMethod = "POST"
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.upload(for: request, from: body)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let failure = try? JSONDecoder().decode(Failure.self, from: data)
            throw ServerError(status: status, message: failure?.error.message ?? "ModelServing HTTP \(status)")
        }
        return data
    }

    public func chat(_ messages: [Message], maxTokens: Int? = nil) async throws -> String {
        struct Input: Encodable {
            let model = "apple-foundation"
            let messages: [Message]
            let max_tokens: Int?
        }
        struct Output: Decodable {
            struct Choice: Decodable { let message: Message }
            let choices: [Choice]
        }
        let body = try JSONEncoder().encode(Input(messages: messages, max_tokens: maxTokens))
        let response = try await post("chat/completions", body: body)
        guard let first = try JSONDecoder().decode(Output.self, from: response).choices.first else {
            throw ServerError(status: 200, message: "No chat completion returned.")
        }
        return first.message.content
    }

    /// Returns a mono 24 kHz WAV including the RIFF header.
    public func speech(_ text: String, voice: String = "af_heart", speed: Double = 1) async throws -> Data {
        struct Input: Encodable {
            let model = "kokoro"
            let response_format = "wav"
            let input, voice: String
            let speed: Double
        }
        let body = try JSONEncoder().encode(Input(input: text, voice: voice, speed: speed))
        return try await post("audio/speech", body: body)
    }

    public func transcribe(_ audio: Data, fileExtension: String = "wav", language: String? = nil) async throws -> String {
        struct Output: Decodable { let text: String }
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
        if let language { field("language", language) }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.\(fileExtension)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(audio)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let response = try await post("audio/transcriptions", body: body, type: "multipart/form-data; boundary=\(boundary)")
        return try JSONDecoder().decode(Output.self, from: response).text
    }
}
