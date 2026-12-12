import AVFoundation
import Foundation
import FoundationModels
import ModelServingSpeech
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
    package var detailed: Bool?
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
    package var evidence: HuPEREvidence?
    package var transcription: AlignedTranscription?
    package var speechWords: [KokoroSpeechEngine.Word]?
    package var error: String?
    package var status: Int?

    package init(ready: Bool? = nil, chunk: Chunk? = nil, done: Bool? = nil, text: String? = nil,
                 audio: Data? = nil, evidence: HuPEREvidence? = nil, transcription: AlignedTranscription? = nil,
                 speechWords: [KokoroSpeechEngine.Word]? = nil, error: String? = nil, status: Int? = nil) {
        self.ready = ready
        self.chunk = chunk
        self.done = done
        self.text = text
        self.audio = audio
        self.evidence = evidence
        self.transcription = transcription
        self.speechWords = speechWords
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

package func loadEngine(_ model: String, directory: URL) async throws -> Infer {
    switch model {
    case "kokoro": return try await speech(directory: directory)
    case "whisper-1": return try await whisper(directory: directory)
    case "huper": return try await huper(directory: directory)
    case "apple-foundation":
        guard #available(macOS 26, iOS 26, *) else {
            throw Failure("Apple Intelligence chat requires macOS 26 or iOS 26.")
        }
        return try chat()
    default: throw Failure("Unknown model.")
    }
}

private func speech(directory: URL) async throws -> Infer {
    let engine: KokoroSpeechEngine
    do {
        engine = try await KokoroSpeechEngine.load(directory: directory)
    } catch let error as KokoroSpeechEngine.SynthesisError {
        throw Failure(error.localizedDescription)
    }
    return { request, emit in
        guard let voice = request.voice, let input = request.input else {
            throw Failure("Unknown Kokoro voice or missing input.")
        }
        let detailed = request.detailed == true
        do {
            let result = try await engine.render(input, voice: voice, speed: request.speed ?? 1,
                                                 aligned: detailed, checkActive: checkActive, emit: emit.map { callback in
                { @Sendable bytes in callback(Chunk(bytes: bytes)) }
            })
            return Reply(audio: emit == nil ? result.pcm : nil, speechWords: detailed ? result.words : nil)
        } catch let error as KokoroSpeechEngine.SynthesisError {
            throw Failure(error.localizedDescription)
        }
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
              audio.length > 0 else {
            throw Failure("Provide a readable audio file up to 30 minutes long.")
        }
        let duration = Double(audio.length) / audio.fileFormat.sampleRate
        guard duration <= 1800 else { throw Failure("Provide a readable audio file up to 30 minutes long.") }
        let detailed = request.detailed == true
        let options = DecodingOptions(
            verbose: false, task: .transcribe, language: request.language,
            detectLanguage: request.language == nil, skipSpecialTokens: true,
            withoutTimestamps: !detailed, wordTimestamps: detailed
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
        let results = try await kit.transcribe(audioPath: path, decodeOptions: options)
        let text = results.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if detailed {
            return Reply(transcription: AlignedTranscription(text: text, duration: duration, results: results))
        }
        return Reply(text: text)
    }
}

@available(macOS 26, iOS 26, *)
private func chat() throws -> Infer {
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
