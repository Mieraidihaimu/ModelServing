#if os(iOS)
import Foundation
import FoundationModels
import InferenceEngine

extension ModelServingClient {
    public func status(_ model: LocalModel) -> ModelStatus {
        switch model {
        case .chat:
            switch SystemLanguageModel.default.availability {
            case .available: return .ready
            case .unavailable(.deviceNotEligible): return .unavailable("This device doesn’t support Apple Intelligence.")
            case .unavailable(.appleIntelligenceNotEnabled): return .unavailable("Enable Apple Intelligence in Settings.")
            case .unavailable(.modelNotReady): return .unavailable("Apple Intelligence is still preparing the model.")
            default: return .unavailable("Apple Intelligence is unavailable.")
            }
        case .speech:
            #if targetEnvironment(simulator)
            return .unavailable("Kokoro needs a physical iPhone with Metal.")
            #else
            break
            #endif
        case .transcription: break
        }
        do { return try store.installed(model) ? .ready : .needsDownload }
        catch { return .unavailable(error.localizedDescription) }
    }

    /// Call after the user approves the download. Inference never initiates installation.
    public func prepare(_ model: LocalModel) async throws {
        if case .unavailable(let reason) = status(model) { throw ServerError(status: 503, message: reason) }
        guard model != .chat else { return }
        try await store.install(model) { url in
            let (temp, response) = try await URLSession.shared.download(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                try? FileManager.default.removeItem(at: temp)
                throw URLError(.badServerResponse)
            }
            return temp
        }
    }

    /// Release the cached model on memory warnings or when leaving the foreground.
    public func unload() async {
        await LocalRuntime.shared.unload()
    }

    private func run(_ model: LocalModel, _ request: Request, emit: Emit? = nil) async throws -> Reply {
        try Task.checkCancellation()
        switch status(model) {
        case .unavailable(let reason): throw ServerError(status: 503, message: reason)
        case .needsDownload: throw ServerError(status: 503, message: "Download \(model.rawValue) with prepare first.")
        case .ready: break
        }
        return try await LocalRuntime.shared.run(request, directory: store.directory(model),
                                                 verify: { try store.verify(model) }, emit: emit)
    }

    // The engines emit synchronously from their own queues. Keep callbacks on the
    // caller's actor and join the producer before deleting any temporary audio.
    private func stream(_ model: LocalModel, _ request: Request, isolation: isolated (any Actor)?,
                        receive: (Chunk) async throws -> Void) async throws {
        let (events, continuation) = AsyncThrowingStream<Chunk, Error>.makeStream()
        let producer = Task {
            do {
                _ = try await run(model, request) { continuation.yield($0) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        do {
            for try await chunk in events {
                try Task.checkCancellation()
                try await receive(chunk)
            }
            try Task.checkCancellation()
        } catch {
            producer.cancel()
            await producer.value
            throw error
        }
    }

    private func prompt(_ messages: [Message], _ maxTokens: Int?) throws -> Request {
        guard messages.last?.role == "user", (1...4096).contains(maxTokens ?? 1),
              messages.enumerated().allSatisfy({ index, message in
                  !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                  (["user", "assistant"].contains(message.role) ||
                   (index == 0 && ["system", "developer"].contains(message.role)))
              }) else { throw ServerError(status: 400, message: "Expected text ending in a user prompt and 1–4096 tokens.") }
        var request = Request()
        request.messages = messages.map { InferenceEngine.Message($0.role, $0.content) }
        request.max_tokens = maxTokens
        return request
    }

    public func chat(_ messages: [Message], maxTokens: Int? = nil) async throws -> String {
        try await run(.chat, prompt(messages, maxTokens)).text ?? ""
    }

    public func streamChat(
        _ messages: [Message], maxTokens: Int? = nil, isolation: isolated (any Actor)? = #isolation,
        onDelta: (String) async throws -> Void
    ) async throws {
        try await stream(.chat, prompt(messages, maxTokens), isolation: isolation) {
            if let text = $0.text { try await onDelta(text) }
        }
    }

    private func utterance(_ text: String, _ voice: String, _ speed: Double) throws -> Request {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, text.unicodeScalars.count <= 4096, (0.5...2).contains(speed) else {
            throw ServerError(status: 400, message: "Use 1–4096 characters and a speed from 0.5 to 2.")
        }
        var request = Request()
        request.input = input
        request.voice = voice.isEmpty || voice == "alloy" ? "af_heart" : voice
        request.speed = Float(speed)
        return request
    }

    public func speech(_ text: String, voice: String = "af_heart", speed: Double = 1) async throws -> Data {
        let reply = try await run(.speech, utterance(text, voice, speed))
        guard let audio = reply.audio else { throw URLError(.cannotDecodeContentData) }
        return Self.wav(audio)
    }

    static func wav(_ pcm: Data) -> Data {
        var data = Data("RIFF".utf8)
        func append(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        append(UInt32(pcm.count + 36))
        data.append(Data("WAVEfmt ".utf8))
        append(16)
        append(0x00010001) // PCM, one channel
        append(24000)
        append(48000)
        append(0x00100002) // block alignment 2, 16 bits per sample
        data.append(Data("data".utf8))
        append(UInt32(pcm.count))
        data.append(pcm)
        return data
    }

    public func streamSpeech(
        _ text: String, voice: String = "af_heart", speed: Double = 1, isolation: isolated (any Actor)? = #isolation,
        onAudio: (Data) async throws -> Void
    ) async throws {
        try await stream(.speech, utterance(text, voice, speed), isolation: isolation) {
            if let audio = $0.bytes { try await onAudio(audio) }
        }
    }

    private func recording(_ audio: Data, _ ext: String, _ language: String?) throws -> (Request, URL) {
        guard ["wav", "m4a", "mp3", "mp4", "aac", "flac", "aiff", "caf"].contains(ext.lowercased()),
              !audio.isEmpty, audio.count <= 25 << 20 else {
            throw ServerError(status: 400, message: "Choose a supported recording up to 25 MiB.")
        }
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString).appendingPathExtension(ext)
        try audio.write(to: file, options: .atomic)
        var request = Request()
        request.file = file.path
        request.language = language
        return (request, file)
    }

    public func transcribe(_ audio: Data, fileExtension: String = "wav", language: String? = nil) async throws -> String {
        let (request, file) = try recording(audio, fileExtension, language)
        defer { try? FileManager.default.removeItem(at: file) }
        return try await run(.transcription, request).text ?? ""
    }

    public func streamTranscription(
        _ audio: Data, fileExtension: String = "wav", language: String? = nil, isolation: isolated (any Actor)? = #isolation,
        onDelta: (String) async throws -> Void
    ) async throws {
        let (request, file) = try recording(audio, fileExtension, language)
        defer { try? FileManager.default.removeItem(at: file) }
        try await stream(.transcription, request, isolation: isolation) {
            if let text = $0.text { try await onDelta(text) }
        }
    }
}
#endif
