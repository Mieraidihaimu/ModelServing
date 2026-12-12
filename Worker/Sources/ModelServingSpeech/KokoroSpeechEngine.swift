import Foundation
import KokoroSwift
import Metal
import MLX
import MLXUtilsLibrary
import os
import ZIPFoundation

/// Embedded Kokoro synthesis for Apple Silicon Macs and physical iOS devices.
/// The model and its mutable language and voice state are accessed on the speech queue.
public final class KokoroSpeechEngine: @unchecked Sendable {
    public struct Word: Codable, Sendable {
        public let text: String
        public let start: Double?
        public let end: Double?
    }

    public struct Output: Sendable {
        /// Signed 16-bit mono WAV at 24 kHz, including the RIFF header.
        public let audio: Data
        public let duration: Double
        public let words: [Word]
    }

    public struct SynthesisError: LocalizedError, Sendable {
        public let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private let model: KokoroTTS
    private let styles: [String: MLXArray]
    public let voices: [String]

    private init(weights: URL, styles: [String: MLXArray]) {
        model = KokoroTTS(modelPath: weights)
        self.styles = styles
        voices = styles.keys.compactMap(Self.voiceID).sorted()
    }

    private static func voiceID(_ name: String) -> String? {
        guard name.hasSuffix(".npy"), !name.contains("/"), name.count > 4 else { return nil }
        return String(name.dropLast(4))
    }

    /// Lists IDs in an existing voices.npz archive without loading the model or allocating GPU memory.
    public static func voiceIDs(in directory: URL) throws -> [String] {
        let archive = try Archive(url: directory.appending(path: "voices.npz"), accessMode: .read)
        let ids = Set(archive.filter { $0.type == .file }.compactMap { voiceID($0.path) }).sorted()
        guard !ids.isEmpty else { throw SynthesisError("Cannot read voices.npz.") }
        return ids
    }

    public static func load(directory: URL) async throws -> KokoroSpeechEngine {
        #if targetEnvironment(simulator)
        throw SynthesisError("Kokoro needs a physical iPhone with Metal.")
        #else
        let weights = directory.appending(path: "kokoro-v1_0.safetensors")
        let voices = directory.appending(path: "voices.npz")
        for url in [weights, voices] {
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 1024 else {
                throw SynthesisError("Missing Kokoro weights or voices. Use a directory containing the downloaded resources.")
            }
        }
        return try await SpeechWorkQueue.shared.run {
            guard MTLCreateSystemDefaultDevice() != nil else { throw SynthesisError("Metal GPU unavailable.") }
            GPU.set(cacheLimit: 128 * 1024 * 1024)
            guard let styles = NpyzReader.read(fileFromPath: voices), !styles.isEmpty else {
                throw SynthesisError("Cannot read voices.npz.")
            }
            return KokoroSpeechEngine(weights: weights, styles: styles)
        }
        #endif
    }

    /// Pauses new GPU work and synchronously drains the queue and MLX stream.
    @MainActor public static func suspendAndDrain() {
        SpeechWorkQueue.shared.suspendAndDrain()
    }

    @MainActor public static func resume() {
        SpeechWorkQueue.shared.resume()
    }

    public func synthesize(_ text: String, voice: String = "af_heart", speed: Double = 1) async throws -> Output {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, text.unicodeScalars.count <= 4096, (0.5...2).contains(speed) else {
            throw SynthesisError("Use 1–4096 characters and a speed from 0.5 to 2.")
        }
        let result = try await render(input, voice: voice, speed: Float(speed), aligned: true)
        return Output(audio: Self.wav(result.pcm), duration: result.duration, words: result.words)
    }

    package struct Rendered: Sendable {
        package var pcm = Data()
        package var words: [Word] = []
        package var duration: Double { Double(pcm.count / 2) / 24_000 }
    }

    package func render(_ input: String, voice: String, speed: Float, aligned: Bool,
                        checkActive: @Sendable () async throws -> Void = {},
                        emit: (@Sendable (Data) throws -> Void)? = nil) async throws -> Rendered {
        var result = Rendered()
        // Keep each utterance below Kokoro's phoneme window.
        var remaining = input[...]
        var first = true
        while !remaining.isEmpty {
            // Start playback after one short phrase. Use the same boundaries for both buffered APIs.
            var chunk = remaining.prefix(emit != nil && first ? 100 : 220)
            first = false
            if emit != nil, let end = chunk.indices.first(where: {
                ".!?".contains(chunk[$0]) && remaining[remaining.index(after: $0)...].first?.isWhitespace == true
            }) {
                chunk = chunk[...end]
            } else if chunk.endIndex != remaining.endIndex,
                      let split = chunk.lastIndex(where: { $0.isWhitespace }), split > chunk.startIndex {
                chunk = chunk[..<split]
            }
            remaining = remaining[chunk.endIndex...].drop(while: { $0.isWhitespace })
            try await checkActive()
            let phrase = String(chunk)
            let offset = result.duration
            let (data, words) = try await SpeechWorkQueue.shared.run { [self] in
                guard let style = styles[voice + ".npy"] else { throw SynthesisError("Unknown Kokoro voice.") }
                let (samples, tokens) = try model.generateAudio(
                    voice: style, language: voice.hasPrefix("a") ? .enUS : .enGB, text: phrase, speed: speed
                )
                guard !samples.isEmpty, samples.allSatisfy(\.isFinite) else {
                    throw SynthesisError("Kokoro returned invalid audio.")
                }
                let frames = samples.map { Int16(max(-1, min(1, $0)) * 32767).littleEndian }
                let data = frames.withUnsafeBytes { Data($0) }
                var words: [Word] = []
                if aligned, let tokens {
                    let duration = Double(samples.count) / 24_000
                    words = tokens.map { token in
                        guard let start = token.start_ts, let end = token.end_ts,
                              start.isFinite, end.isFinite, start >= 0, start <= duration, end >= start else {
                            return Word(text: token.text, start: nil, end: nil)
                        }
                        return Word(text: token.text, start: offset + start, end: offset + min(end, duration))
                    }
                }
                return (data, words)
            }
            if let emit {
                // Bound pipe frames and base64 event sizes.
                let size = 24 * 1024
                for start in stride(from: 0, to: data.count, by: size) {
                    try Task.checkCancellation()
                    try emit(data.subdata(in: start..<min(start + size, data.count)))
                }
            } else {
                result.pcm.append(data)
                result.words.append(contentsOf: words)
            }
        }
        return result
    }

    package static func wav(_ pcm: Data) -> Data {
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
}

// MLX makes blocking dispatch calls. Keep all GPU work off the cooperative executor.
private final class SpeechWorkQueue: @unchecked Sendable {
    static let shared = SpeechWorkQueue()
    private let queue = DispatchQueue(label: "local.modelserving.mlx")
    private let suspended = OSAllocatedUnfairLock(initialState: false)
    private var usedGPU = false // only accessed on queue

    func run<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let result: Value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !cancelled.withLock({ $0 }) else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    guard !self.suspended.withLock({ $0 }) else {
                        continuation.resume(throwing: KokoroSpeechEngine.SynthesisError("Resume speech when the app is active."))
                        return
                    }
                    if !self.usedGPU { self.usedGPU = MTLCreateSystemDefaultDevice() != nil }
                    continuation.resume(with: Result(catching: work))
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
        try Task.checkCancellation()
        return result
    }

    func suspendAndDrain() {
        suspended.withLock { $0 = true }
        queue.sync {
            guard usedGPU else { return }
            Stream.gpu.synchronize()
            GPU.clearCache()
        }
    }

    func resume() {
        suspended.withLock { $0 = false }
    }
}
