#if os(iOS)
import AVFoundation
import Foundation
import os
import Testing
@testable import ModelServingClient

private func temporaryFolder() throws -> URL {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

@Test func manifestAndFailedDownload() async throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = ModelStore(root: folder)
    #expect(try store.assets(.chat).isEmpty)
    #expect(try store.assets(.speech).count == 2)
    let files = try store.assets(.transcription)
    #expect(files.count == 22)
    #expect(files.allSatisfy { $0.source.host == "huggingface.co" && $0.checksum.count == 64 })
    #expect(files.last?.source.lastPathComponent == "tokenizer_config.json")
    let huper = try store.assets(.phonemes)
    #expect(huper.count == 7)
    #expect(huper.allSatisfy { $0.checksum.count == 64 && $0.source.path.contains("/BarrySong/HuPER-CoreML/resolve/") })
    #expect(huper.contains { $0.path == "HuPER.mlmodelc/weights/weight.bin" })
    let badFile = folder.appending(path: "invalid")
    try Data("damaged".utf8).write(to: badFile)
    do {
        try await store.install(.speech) { _ in badFile }
        Issue.record("Accepted corrupt weights")
    } catch let error as ModelServingClient.ServerError {
        #expect(error.status == 502)
    }
    #expect(try !store.installed(.speech))
    #expect(!FileManager.default.fileExists(atPath: badFile.path))
}

@Test func validationAndAvailability() async throws {
    let client = ModelServingClient(modelsDirectory: URL.temporaryDirectory.appending(path: UUID().uuidString))
    #expect(client.status(.transcription) == .needsDownload)
    #expect(client.status(.phonemes) == .needsDownload)
    #if targetEnvironment(simulator)
    if case .unavailable = client.status(.speech) {} else { Issue.record("Simulator must not load MLX") }
    #endif
    await #expect(throws: ModelServingClient.ServerError.self) { try await client.chat([]) }
    await #expect(throws: ModelServingClient.ServerError.self) { try await client.speech("Hello", speed: 3) }
    await #expect(throws: ModelServingClient.ServerError.self) { try await client.transcribe(Data([1]), fileExtension: "../") }
    await #expect(throws: ModelServingClient.ServerError.self) { try await client.phonemes(samples: [.nan], sampleRate: 16_000) }
    do {
        try await client.streamTranscription(Data([1])) { _ in Issue.record("Unexpected chunk") }
        Issue.record("Expected missing model")
    } catch let error as ModelServingClient.ServerError {
        #expect(error.status == 503)
    }
}

@Test func rejectCorruptSpeechMigrationWithoutDownloading() async throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = ModelStore(root: folder.appending(path: "models"))
    let source = folder.appending(path: "existing")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    let weights = source.appending(path: "kokoro-v1_0.safetensors")
    let damaged = Data("damaged".utf8)
    try damaged.write(to: weights)
    do {
        try await store.install(.speech, migratingFrom: source, progress: nil) { _, _ in
            Issue.record("Migration attempted a download")
            throw URLError(.notConnectedToInternet)
        }
        Issue.record("Accepted corrupt weights")
    } catch let error as ModelServingClient.ServerError {
        #expect(error.status == 422)
    }
    #expect(try !store.installed(.speech))
    #expect(try Data(contentsOf: weights) == damaged)
    #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory(.speech).path).isEmpty)
}

@Test func playableWave() throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "test.wav")
    try ModelServingClient.wav(Data(repeating: 0, count: 48000)).write(to: file)
    let audio = try AVAudioFile(forReading: file)
    #expect(audio.length == 24000)
    #expect(audio.fileFormat.sampleRate == 24000)
    #expect(audio.fileFormat.channelCount == 1)

    let samples: [Float] = [0, -0.23, 0.027, 1]
    let floatFile = folder.appending(path: "float.wav")
    try ModelServingClient.phonemeWave(samples, sampleRate: 48_000).write(to: floatFile)
    let pcm = try AVAudioFile(forReading: floatFile)
    #expect(pcm.fileFormat.sampleRate == 48_000)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: pcm.processingFormat, frameCapacity: 4))
    try pcm.read(into: buffer)
    let channel = try #require(buffer.floatChannelData?[0])
    #expect(Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))) == samples)
}

private let fixtures = Bundle.module.resourceURL!.appending(path: "Fixtures")

private let liveInstall = ProcessInfo.processInfo.environment["MODELSERVING_LIVE_INSTALL"] == "1"
private let kokoroFixture = ProcessInfo.processInfo.environment["MODELSERVING_KOKORO_FIXTURE"]

@Suite(.serialized)
struct OfflineModelTests {
    @Test(.enabled(if: kokoroFixture != nil))
    func realKokoroMigration() async throws {
        let source = URL(filePath: try #require(kokoroFixture))
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let linkedSource = folder.appending(path: "linked")
        try FileManager.default.createDirectory(at: linkedSource, withIntermediateDirectories: true)
        for name in ModelStore.speechAssetSizes.keys {
            try FileManager.default.createSymbolicLink(at: linkedSource.appending(path: name),
                                                       withDestinationURL: source.appending(path: name))
        }
        let store = ModelStore(root: folder)
        let client = ModelServingClient(modelsDirectory: folder)
        let progress = OSAllocatedUnfairLock(initialState: [ModelServingClient.SpeechInstallProgress]())
        try await client.prepareSpeech(migratingFrom: linkedSource) { update in
            progress.withLock { $0.append(update) }
        }
        let updates = progress.withLock { $0 }
        #expect(updates.map(\.completedBytes) == [0, 327_115_152, ModelServingClient.speechDownloadSize])
        #expect(updates.allSatisfy { $0.totalBytes == ModelServingClient.speechDownloadSize })
        let voices = try client.speechVoices()
        #expect(voices == voices.sorted())
        #expect(voices.count == 28)
        #expect(voices.contains("af_heart"))
        #expect(voices.contains("bf_emma"))
        #expect(try store.installed(.speech))
        for name in ModelStore.speechAssetSizes.keys {
            let file = store.directory(.speech).appending(path: name)
            #expect(try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false)
        }
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: fixtures.appending(path: "sample.m4a").path)))
    func realWhisperRoundTrip() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ModelStore(root: folder)
        let client = ModelServingClient(modelsDirectory: folder)
        if liveInstall {
            print("Testing Whisper from a clean network install")
            try await client.prepare(.transcription)
        } else {
            // Exercise the installer without contacting a model host.
            let assets = try store.assets(.transcription)
            try await store.install(.transcription) { url in
                let asset = try #require(assets.first { $0.source == url })
                let temp = folder.appending(path: UUID().uuidString)
                try FileManager.default.copyItem(at: fixtures.appending(path: "whisper-1/" + asset.path), to: temp)
                return temp
            }
        }
        try await store.install(.transcription) { _ in throw URLError(.notConnectedToInternet) }
        #expect(client.status(.transcription) == .ready)
        let data = try Data(contentsOf: fixtures.appending(path: "sample.m4a"))
        let transcript = try await client.transcribe(data, fileExtension: "m4a", language: "en")
        #expect(transcript.localizedCaseInsensitiveContains("apple"))
        let repeated = try Data(contentsOf: fixtures.appending(path: "repeated-word.wav"))
        async let detailed = client.transcribeDetailed(repeated, language: "en")
        async let overlapping = client.transcribe(data, fileExtension: "m4a", language: "en")
        let (timed, secondTranscript) = try await (detailed, overlapping)
        #expect(secondTranscript.localizedCaseInsensitiveContains("apple"))
        #expect(abs(timed.duration - 4.1) < 0.001)
        #expect(timed.text.localizedCaseInsensitiveContains("banana"))
        #expect(!timed.segments.isEmpty)
        let apples = timed.words.filter { $0.text.lowercased().hasPrefix("apple") }
        #expect(apples.count == 2)
        let firstStart = try #require(apples.first?.start)
        let lastStart = try #require(apples.last?.start)
        #expect(firstStart > 1.9 && lastStart > firstStart)
        #expect(apples.allSatisfy { word in
            guard let start = word.start, let end = word.end, let probability = word.probability else { return false }
            return end > start && end <= timed.duration && (0...1).contains(probability)
        })
        var streamed = ""
        try await client.streamTranscription(data, fileExtension: "m4a") { streamed += $0 }
        #expect(streamed.localizedCaseInsensitiveContains("apple"))
        #expect(streamed.localizedCaseInsensitiveContains("noon"))
        struct Stopped: Error {}
        await #expect(throws: Stopped.self) {
            try await client.streamTranscription(data, fileExtension: "m4a", language: "en") { _ in throw Stopped() }
        }
        await client.unload()
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: fixtures.appending(path: "huper/vocab.json").path) &&
                   FileManager.default.fileExists(atPath: fixtures.appending(path: "sample.m4a").path)))
    func realHuPERRoundTrip() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ModelStore(root: folder)
        let assets = try store.assets(.phonemes)
        try await store.install(.phonemes) { url in
            let asset = try #require(assets.first { $0.source == url })
            let temp = folder.appending(path: UUID().uuidString)
            try FileManager.default.copyItem(at: fixtures.appending(path: "huper/" + asset.path), to: temp)
            return temp
        }
        let client = ModelServingClient(modelsDirectory: folder)
        #expect(client.status(.phonemes) == .ready)
        let data = try Data(contentsOf: fixtures.appending(path: "sample.m4a"))
        let evidence = try await client.phonemes(data, fileExtension: "m4a")
        let labels = Set(evidence.tokens.values).union(evidence.blankTokens)
        #expect(evidence.tokens["SH"] == 34)
        #expect(evidence.blankTokens.contains(0))
        #expect(!evidence.rows.isEmpty)
        #expect(evidence.rows.allSatisfy { $0.count == labels.count && $0.allSatisfy(\.isFinite) })
        #expect(evidence.rows.contains { row in
            row.indices.max { row[$0] < row[$1] }.map { !evidence.blankTokens.contains($0) } ?? false
        })
        await client.unload()
    }
}
#endif
