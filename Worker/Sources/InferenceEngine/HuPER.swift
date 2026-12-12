import AVFoundation
import CoreML
import Foundation

package struct HuPEREvidence: Encodable, Sendable {
    package let rows: [[Float]]
    package let tokens: [String: Int]
    package let blankTokens: Set<Int>

    enum CodingKeys: String, CodingKey {
        case rows, tokens
        case blankTokens = "blank_tokens"
    }
}

package func huper(directory: URL) async throws -> Infer {
    let tokens: [String: Int]
    let blanks: Set<Int>
    let model: MLModel
    do {
        let decoder = JSONDecoder()
        let vocab = try decoder.decode([String: Int].self, from: Data(contentsOf: directory.appending(path: "vocab.json")))
        let extras = try decoder.decode([String: Int].self, from: Data(contentsOf: directory.appending(path: "added_tokens.json")))
        tokens = vocab.filter { !$0.key.hasPrefix("<") && $0.key != "|" }
        blanks = Set(vocab.values).subtracting(tokens.values).union(extras.values)
        let indices = Set(tokens.values)
        guard !tokens.isEmpty, indices.count == tokens.count, !blanks.isEmpty,
              indices.isDisjoint(with: blanks) else { throw URLError(.cannotDecodeContentData) }

        let config = MLModelConfiguration()
        // Match VocalCoach and avoid a GPU compilation delay for variable-length clips.
        config.computeUnits = .cpuOnly
        model = try await MLModel.load(contentsOf: directory.appending(path: "HuPER.mlmodelc"), configuration: config)
    } catch {
        try Task.checkCancellation()
        throw Failure("Missing or invalid HuPER assets. Install HuPER or set HUPER_DIR to its model directory.")
    }

    let labels = Set(tokens.values).union(blanks)
    return { request, _ in
        guard let path = request.file else { throw Failure("Provide an audio file for HuPER.") }
        let samples = try HuPERAudio.samples(from: URL(filePath: path))
        try await checkActive()
        let audio = try MLMultiArray(shape: [1, NSNumber(value: samples.count)], dataType: .float32)
        audio.withUnsafeMutableBufferPointer(ofType: Float.self) { input, _ in
            _ = input.update(from: samples)
        }
        let input = try MLDictionaryFeatureProvider(dictionary: ["audio": audio])
        let prediction = try await model.prediction(from: input, options: MLPredictionOptions())
        try Task.checkCancellation()

        guard let values = prediction.featureValue(for: "logprobs")?.multiArrayValue,
              values.dataType == .float32, values.shape.count == 3, values.shape[0].intValue == 1,
              values.shape[1].intValue > 0, values.shape[2].intValue == labels.count,
              labels == Set(0..<labels.count) else { throw URLError(.cannotDecodeContentData) }
        let frameStride = values.strides[1].intValue
        let labelStride = values.strides[2].intValue
        let rows = values.withUnsafeBufferPointer(ofType: Float.self) { output in
            (0..<values.shape[1].intValue).map { frame in
                (0..<labels.count).map { output[frame * frameStride + $0 * labelStride] }
            }
        }
        guard rows.allSatisfy({ $0.allSatisfy(\.isFinite) }) else { throw URLError(.cannotDecodeContentData) }
        return Reply(evidence: HuPEREvidence(rows: rows, tokens: tokens, blankTokens: blanks))
    }
}

private enum HuPERAudio {
    static let modelRate = 16_000.0

    static func samples(from url: URL) throws -> [Float] {
        guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false) else {
            throw Failure("Provide a readable audio file for HuPER.")
        }
        let format = file.processingFormat
        let rate = format.sampleRate
        let channels = Int(format.channelCount)
        let frames = file.length
        guard (1...192_000).contains(rate), (1...8).contains(channels), frames > 0,
              Double(frames) <= rate * 30,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384) else {
            throw Failure("Provide up to 30 seconds of audio at up to 192 kHz and 8 channels.")
        }

        var mono: [Float] = []
        mono.reserveCapacity(Int(frames))
        while file.framePosition < frames {
            try Task.checkCancellation()
            try file.read(into: buffer, frameCount: min(buffer.frameCapacity, AVAudioFrameCount(frames - file.framePosition)))
            guard buffer.frameLength > 0, let data = buffer.floatChannelData else { break }
            let count = Int(buffer.frameLength)
            if channels == 1 {
                mono.append(contentsOf: UnsafeBufferPointer(start: data[0], count: count))
            } else {
                for frame in 0..<count {
                    var sum: Float = 0
                    for channel in 0..<channels { sum += data[channel][frame] }
                    mono.append(sum / Float(channels))
                }
            }
        }
        guard mono.allSatisfy(\.isFinite) else { throw Failure("The audio contains invalid samples.") }
        return try prepare(mono, rate: rate)
    }

    private static func prepare(_ samples: [Float], rate: Double) throws -> [Float] {
        // Use VocalCoach's 20 ms RMS gate and keep 120 ms of context on each side.
        let block = max(1, Int(rate / 50))
        let levels = stride(from: 0, to: samples.count, by: block).map { start in
            let frames = samples[start..<min(start + block, samples.count)]
            return sqrt(frames.reduce(Float.zero) { $0 + $1 * $1 } / Float(frames.count))
        }
        let threshold = max(0.002, (levels.max() ?? 0) * 0.035)
        guard let first = levels.firstIndex(where: { $0 >= threshold }),
              let last = levels.lastIndex(where: { $0 >= threshold }), last - first >= 5 else {
            throw Failure("Provide a recording with clear speech for HuPER.")
        }

        let start = max(0, first - 6) * block
        let end = min(samples.count, (last + 7) * block)
        var converted = try resample(samples[start..<end], rate: rate)
        guard converted.count <= 320_000 else { throw Failure("Keep HuPER speech under 20 seconds.") }
        if converted.count < 16_000 {
            converted.append(contentsOf: repeatElement(0, count: 16_000 - converted.count))
        }
        let mean = converted.reduce(0, +) / Float(converted.count)
        let variance = converted.reduce(Float.zero) { $0 + ($1 - mean) * ($1 - mean) } / Float(converted.count)
        let deviation = (variance + 1e-7).squareRoot()
        guard mean.isFinite, deviation.isFinite else { throw Failure("The audio contains invalid samples.") }
        return converted.map { ($0 - mean) / deviation }
    }

    private static func resample(_ samples: ArraySlice<Float>, rate: Double) throws -> [Float] {
        if rate == modelRate { return Array(samples) }
        guard let inputFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let outputFormat = AVAudioFormat(standardFormatWithSampleRate: modelRate, channels: 1),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat),
              let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let output = AVAudioPCMBuffer(pcmFormat: outputFormat,
                  frameCapacity: AVAudioFrameCount(ceil(Double(samples.count) * modelRate / rate)) + 32),
              let inputChannel = input.floatChannelData?[0], let outputChannel = output.floatChannelData?[0] else {
            throw Failure("The audio could not be resampled for HuPER.")
        }
        input.frameLength = input.frameCapacity
        samples.withUnsafeBufferPointer { frames in
            if let base = frames.baseAddress { inputChannel.update(from: base, count: frames.count) }
        }
        var suppliedInput = false
        let status = converter.convert(to: output, error: nil) { _, status in
            if suppliedInput {
                status.pointee = .endOfStream
                return nil
            }
            suppliedInput = true
            status.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0 else { throw Failure("The audio could not be resampled for HuPER.") }
        return Array(UnsafeBufferPointer(start: outputChannel, count: Int(output.frameLength)))
    }
}
