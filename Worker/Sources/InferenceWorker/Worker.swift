import AVFoundation
import Foundation
import FoundationModels
import KokoroSwift
import Metal
import MLX
import MLXUtilsLibrary
import WhisperKit

struct Message: Decodable {
    let role: String
    let content: String
}

struct Request: Decodable {
    var file, language, input, voice: String?
    var speed: Float?
    var messages: [Message]?
    var temperature: Double?
    var max_tokens: Int?
    var stream: Bool?
}

struct Chunk: Encodable {
    var text: String?
    var bytes: Data?
}

struct Reply: Encodable {
    var ready: Bool?
    var chunk: Chunk?
    var done: Bool?
    var text: String?
    var audio: Data?
    var error: String?
    var status: Int?
}

struct Failure: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

typealias Emit = @Sendable (Chunk) -> Void
typealias Infer = (Request, Emit?) async throws -> Reply

// MLX can block on its own dispatch work. Keep both initialization and
// generation on the same serial queue, off Swift's cooperative executor.
private let speechQueue = DispatchQueue(label: "local.modelserving.mlx")
private func onSpeechQueue<T>(_ work: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        speechQueue.async { continuation.resume(with: Result { try work() }) }
    }
}

private func speech(directory: URL) throws -> Infer {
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
        try await onSpeechQueue {
            guard let voice = request.voice, let style = styles[voice + ".npy"], let input = request.input else {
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
                let (samples, _) = try engine.generateAudio(
                    voice: style, language: voice.hasPrefix("a") ? .enUS : .enGB,
                    text: String(chunk), speed: request.speed ?? 1
                )
                guard !samples.isEmpty, samples.allSatisfy({ $0.isFinite }) else {
                    throw Failure("Kokoro returned invalid audio.")
                }
                let frames = samples.map { Int16(max(-1, min(1, $0)) * 32767).littleEndian }
                frames.withUnsafeBytes { bytes in
                    if let emit {
                        // Bound pipe frames and base64 event sizes.
                        let size = 24 * 1024
                        for start in stride(from: 0, to: bytes.count, by: size) {
                            emit(Chunk(bytes: Data(bytes[start..<min(start + size, bytes.count)])))
                        }
                    } else {
                        pcm.append(contentsOf: bytes)
                    }
                }
            }
            return Reply(audio: emit == nil ? pcm : nil)
        }
    }
}

private func whisper(directory: URL) async throws -> Infer {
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
            skipSpecialTokens: true, withoutTimestamps: true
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

@main
enum Worker {
    static func load() async throws -> Infer {
        let args = CommandLine.arguments
        guard args.count == 3 else { throw Failure("Expected model and resource path.") }
        let directory = URL(filePath: args[2])
        switch args[1] {
        case "kokoro": return try await onSpeechQueue { try speech(directory: directory) }
        case "whisper-1": return try await whisper(directory: directory)
        case "apple-foundation": return try chat()
        default: throw Failure("Unknown model.")
        }
    }

    static func main() async {
        // FD 3 is a private response pipe. Library stdout never enters the protocol.
        let output = FileHandle(fileDescriptor: 3)
        @Sendable func send(_ reply: Reply) {
            do {
                var data = try JSONEncoder().encode(reply)
                data.append(10)
                try output.write(contentsOf: data)
            } catch {
                // A broken or partial frame cannot be recovered on this pipe.
                exit(EXIT_FAILURE)
            }
        }
        let emit: Emit = { send(Reply(chunk: $0)) }
        let infer: Infer
        do {
            infer = try await load()
        } catch {
            send(Reply(error: (error as? Failure)?.message ?? "Model initialization failed. Check local assets.", status: 503))
            return
        }
        send(Reply(ready: true))
        while let line = readLine() {
            do {
                let request = try JSONDecoder().decode(Request.self, from: Data(line.utf8))
                var result = try await infer(request, request.stream == true ? emit : nil)
                result.done = request.stream
                send(result)
            } catch let error as Failure {
                send(Reply(error: error.message, status: 400))
            } catch {
                send(Reply(error: "Inference failed. Check the input format and model context length.", status: 422))
            }
        }
    }
}
