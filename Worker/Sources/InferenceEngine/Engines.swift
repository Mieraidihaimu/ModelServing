import AVFoundation
import Foundation
import FoundationModels
import KokoroSwift
import Metal
import MLX
import MLXUtilsLibrary
import WhisperKit
#if os(iOS)
import UIKit
#endif

func checkActive() async throws {
    try Task.checkCancellation()
    #if os(iOS)
    guard await UIApplication.shared.applicationState == .active else {
        throw Failure("Return to the app to run inference.")
    }
    #endif
}

package struct Message: Decodable, Sendable {
    let role: String
    let content: String
    package init(_ role: String, _ content: String) {
        self.role = role
        self.content = content
    }
}

package struct Request: Decodable, Sendable {
    package var file, language, input, voice: String?
    package var speed: Float?
    package var messages: [Message]?
    package var temperature: Double?
    package var max_tokens: Int?
    package var stream: Bool?
    package init() {}
}

package struct Chunk: Encodable, Sendable {
    package var text: String?
    package var bytes: Data?
}

package struct Reply: Encodable, Sendable {
    package var ready: Bool?
    package var chunk: Chunk?
    package var done: Bool?
    package var text: String?
    package var audio: Data?
    package var error: String?
    package var status: Int?

    package init(ready: Bool? = nil, chunk: Chunk? = nil, done: Bool? = nil, text: String? = nil,
                 audio: Data? = nil, error: String? = nil, status: Int? = nil) {
        self.ready = ready
        self.chunk = chunk
        self.done = done
        self.text = text
        self.audio = audio
        self.error = error
        self.status = status
    }
}

package struct Failure: LocalizedError {
    package let message: String
    package var errorDescription: String? { message }
    package init(_ message: String) { self.message = message }
}

package typealias Emit = @Sendable (Chunk) -> Void
package typealias Infer = (Request, Emit?) async throws -> Reply

// MLX can block on its own dispatch work. Keep both initialization and
// generation on the same serial queue, off Swift's cooperative executor.
private let speechQueue = DispatchQueue(label: "local.modelserving.mlx")
package func onSpeechQueue<T>(_ work: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        speechQueue.async { continuation.resume(with: Result { try work() }) }
    }
}

package func speech(directory: URL) throws -> Infer {
    let weights = directory.appending(path: "kokoro-v1_0.safetensors")
    let voices = directory.appending(path: "voices.npz")
    for url in [weights, voices] {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 1024 else {
            throw Failure("Missing Kokoro weights or voices. Set KOKORO_DIR to the downloaded resources.")
        }
    }
    guard MTLCreateSystemDefaultDevice() != nil else { throw Failure("Metal GPU unavailable.") }
    GPU.set(cacheLimit: 128 * 1024 * 1024)
    guard let styles = NpyzReader.read(fileFromPath: voices), !styles.isEmpty else {
        throw Failure("Cannot read voices.npz.")
    }
    let engine = KokoroTTS(modelPath: weights)
    return { request, emit in
        guard let voice = request.voice, let input = request.input else {
            throw Failure("Unknown Kokoro voice or missing input.")
        }
        // Keep each utterance below Kokoro's phoneme window.
        var remaining = input[...]
        var pcm = Data()
        var first = true
        while !remaining.isEmpty {
            // Start playback after one short phrase. Keep the existing
            // chunk boundaries for buffered synthesis.
            var chunk = remaining.prefix(emit != nil && first ? 100 : 220)
            first = false
            if emit != nil, let end = chunk.indices.first(where: {
                ".!?".contains(chunk[$0]) && remaining[remaining.index(after: $0)...].first?.isWhitespace == true
            }) {
                chunk = chunk[...end]
            } else if chunk.endIndex != remaining.endIndex, let split = chunk.lastIndex(where: { $0.isWhitespace }), split > chunk.startIndex {
                chunk = chunk[..<split]
            }
            remaining = remaining[chunk.endIndex...].drop(while: { $0.isWhitespace })
            try await checkActive()
            let phrase = String(chunk)
            let data = try await onSpeechQueue {
                guard let style = styles[voice + ".npy"] else {
                    throw Failure("Unknown Kokoro voice.")
                }
                let (samples, _) = try engine.generateAudio(
                    voice: style, language: voice.hasPrefix("a") ? .enUS : .enGB,
                    text: phrase, speed: request.speed ?? 1
                )
                guard !samples.isEmpty, samples.allSatisfy({ $0.isFinite }) else {
                    throw Failure("Kokoro returned invalid audio.")
                }
                let frames = samples.map { Int16(max(-1, min(1, $0)) * 32767).littleEndian }
                return frames.withUnsafeBytes { Data($0) }
            }
            if let emit {
                // Bound pipe frames and base64 event sizes.
                let size = 24 * 1024
                for start in stride(from: 0, to: data.count, by: size) {
                    try Task.checkCancellation()
                    emit(Chunk(bytes: data.subdata(in: start..<min(start + size, data.count))))
                }
            } else {
                pcm.append(data)
            }
        }
        return Reply(audio: emit == nil ? pcm : nil)
    }
}

package func whisper(directory: URL) async throws -> Infer {
    let model = directory.appending(path: "argmaxinc/whisperkit-coreml/openai_whisper-base")
    let tokenizer = directory.appending(path: "openai/whisper-base")
    for file in ["tokenizer.json", "tokenizer_config.json"] {
        guard FileManager.default.isReadableFile(atPath: tokenizer.appending(path: file).path) else {
            throw Failure("Missing Whisper Base tokenizer. Set WHISPER_DIR to the models directory.")
        }
    }
    let kit = try await WhisperKit(WhisperKitConfig(
        modelFolder: model.path, tokenizerFolder: tokenizer, verbose: false,
        logLevel: .error, load: true, download: false
    ))
    return { request, emit in
        guard let path = request.file, let audio = try? AVAudioFile(forReading: URL(filePath: path)),
              audio.length > 0, Double(audio.length) / audio.processingFormat.sampleRate <= 1800 else {
            throw Failure("Provide a readable audio file up to 30 minutes long.")
        }
        let options = DecodingOptions(
            verbose: false, task: .transcribe, language: request.language,
            detectLanguage: request.language == nil, skipSpecialTokens: true, withoutTimestamps: true
        )
        // With sequential decoding, these are committed windows in file
        // order. Token progress can be revised on a decoder retry.
        if let emit {
            kit.segmentDiscoveryCallback = { segments in
                for segment in segments where !segment.text.isEmpty {
                    emit(Chunk(text: segment.text))
                }
            }
        }
        defer { kit.segmentDiscoveryCallback = nil }
        let segments = try await kit.transcribe(audioPath: path, decodeOptions: options)
        return Reply(text: segments.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

package func chat() throws -> Infer {
    let model = SystemLanguageModel.default
    guard case .available = model.availability else {
        throw Failure("Apple Intelligence is unavailable. Check System Settings and on-device model availability.")
    }
    return { request, emit in
        guard let messages = request.messages, let prompt = messages.last else {
            throw Failure("Expected a user prompt.")
        }
        // A fresh transcript per call prevents history escaping between clients.
        let entries: [Transcript.Entry] = messages.dropLast().map { message in
            let segments: [Transcript.Segment] = [.text(.init(content: message.content))]
            switch message.role {
            case "system", "developer": return .instructions(.init(segments: segments, toolDefinitions: []))
            case "assistant": return .response(.init(assetIDs: [], segments: segments))
            default: return .prompt(.init(segments: segments))
            }
        }
        let session = LanguageModelSession(model: model, transcript: Transcript(entries: entries))
        let options = GenerationOptions(
            samplingMode: request.temperature == 0 ? .greedy : nil,
            temperature: request.temperature, maximumResponseTokens: request.max_tokens
        )
        if let emit {
            // Snapshots are cumulative. Work in UTF-8 so a combining mark
            // added to the last character is still delivered.
            var previous = ""
            for try await snapshot in session.streamResponse(to: prompt.content, options: options) {
                let content = snapshot.content
                guard content.utf8.starts(with: previous.utf8) else {
                    throw Failure("The model revised previously streamed text.")
                }
                let delta = content.utf8.dropFirst(previous.utf8.count)
                if !delta.isEmpty { emit(Chunk(text: String(decoding: delta, as: UTF8.self))) }
                previous = content
            }
            return Reply()
        }
        let response = try await session.respond(to: prompt.content, options: options)
        return Reply(text: response.content)
    }
}
