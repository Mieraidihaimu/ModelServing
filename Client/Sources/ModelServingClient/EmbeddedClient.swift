#if os(iOS)
import Foundation
import FoundationModels
import InferenceEngine
import ModelServingSpeech

extension ModelServingClient {
    public func status(_ model: LocalModel) -> ModelStatus {
        switch model {
        case .chat:
            guard #available(iOS 26, *) else { return .unavailable("Apple Intelligence chat requires iOS 26.") }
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
        case .transcription, .phonemes: break
        }
        do { return try store.installed(model) ? .ready : .needsDownload }
        catch { return .unavailable(error.localizedDescription) }
    }

    /// Call after the user approves the download. Inference never initiates installation.
    public func prepare(_ model: LocalModel) async throws {
        if case .unavailable(let reason) = status(model) { throw ServerError(status: 503, message: reason) }
        if model == .speech {
            try await prepareSpeech()
            return
        }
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

    public struct SpeechInstallProgress: Sendable {
        public let completedBytes: Int64
        public let totalBytes: Int64
    }

    /// Total size of the pinned weights and voice archive for a clean install.
    public static var speechDownloadSize: Int64 { ModelStore.speechDownloadSize }

    /// With a source directory, install from its verified files and perform no downloads.
    /// Progress includes files reused from a previous installation attempt.
    @concurrent
    public func prepareSpeech(migratingFrom source: URL? = nil,
                              onProgress: @escaping @Sendable (SpeechInstallProgress) -> Void = { _ in }) async throws {
        try await store.install(.speech, migratingFrom: source, progress: {
            onProgress(.init(completedBytes: $0, totalBytes: Self.speechDownloadSize))
        }) { url, progress in
            try await SpeechDownload(progress: progress).download(from: url)
        }
    }

    /// Sorted Kokoro voice IDs in the installed model, suitable for restoring a saved selection.
    public func speechVoices() throws -> [String] {
        guard try store.installed(.speech) else {
            throw ServerError(status: 503, message: "Install Kokoro with prepareSpeech first.")
        }
        return try KokoroSpeechEngine.voiceIDs(in: store.directory(.speech))
    }

    /// Release the cached model on memory warnings or when leaving the foreground.
    public func unload() async {
        await LocalRuntime.shared.unload()
    }

    /// Call synchronously when the app begins resigning active to finish in-flight GPU work.
    @MainActor public static func suspendSpeechAndDrain() { KokoroSpeechEngine.suspendAndDrain() }

    /// Call when the app becomes active to allow synthesis again.
    @MainActor public static func resumeSpeech() { KokoroSpeechEngine.resume() }

    private func run(_ model: LocalModel, _ request: Request, emit: Emit? = nil) async throws -> Reply {
        try Task.checkCancellation()
        switch status(model) {
        case .unavailable(let reason): throw ServerError(status: 503, message: reason)
        case .needsDownload: throw ServerError(status: 503, message: "Download \(model.rawValue) with prepare first.")
        case .ready: break
        }
        return try await LocalRuntime.shared.run(request, model: model.rawValue, directory: store.directory(model),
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
        KokoroSpeechEngine.wav(pcm)
    }

    /// Synthesizes a WAV and Kokoro's word timings in one buffered call.
    public func speechDetailed(_ text: String, voice: String = "af_heart", speed: Double = 1) async throws -> DetailedSpeech {
        var request = try utterance(text, voice, speed)
        request.detailed = true
        let reply = try await run(.speech, request)
        guard let audio = reply.audio, let words = reply.speechWords else { throw URLError(.cannotDecodeContentData) }
        return DetailedSpeech(audio: Self.wav(audio), duration: Double(audio.count / 2) / 24_000,
                              words: words.map { .init(text: $0.text, start: $0.start, end: $0.end) })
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
        guard Self.audioExtensions.contains(ext.lowercased()),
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

    /// Recognizes phonemes from an encoded recording up to 30 seconds and 25 MiB.
    public func phonemes(_ audio: Data, fileExtension: String = "wav") async throws -> PhonemeEvidence {
        let (request, file) = try recording(audio, fileExtension, nil)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let evidence = try await run(.phonemes, request).evidence else { throw URLError(.cannotDecodeContentData) }
        return PhonemeEvidence(rows: evidence.rows, tokens: evidence.tokens, blankTokens: evidence.blankTokens)
    }

    public func transcribe(_ audio: Data, fileExtension: String = "wav", language: String? = nil) async throws -> String {
        let (request, file) = try recording(audio, fileExtension, language)
        defer { try? FileManager.default.removeItem(at: file) }
        return try await run(.transcription, request).text ?? ""
    }

    /// Transcribes with segment and word times measured from the beginning of the recording.
    public func transcribeDetailed(_ audio: Data, fileExtension: String = "wav", language: String? = nil) async throws -> DetailedTranscription {
        let (recording, file) = try recording(audio, fileExtension, language)
        defer { try? FileManager.default.removeItem(at: file) }
        var request = recording
        request.detailed = true
        guard let result = try await run(.transcription, request).transcription else { throw URLError(.cannotDecodeContentData) }
        func word(_ item: AlignedTranscription.Word) -> DetailedTranscription.Word {
            .init(text: item.text, start: item.start, end: item.end, probability: item.probability)
        }
        let segments: [DetailedTranscription.Segment] = result.segments.map {
            .init(text: $0.text, start: $0.start, end: $0.end, words: $0.words?.map(word))
        }
        return DetailedTranscription(text: result.text, duration: result.duration,
                                     segments: segments, words: segments.flatMap { $0.words ?? [] })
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
