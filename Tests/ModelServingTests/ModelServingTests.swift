#if os(iOS)
import AVFoundation
import Foundation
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
    #if targetEnvironment(simulator)
    if case .unavailable = client.status(.speech) {} else { Issue.record("Simulator must not load MLX") }
    #endif
    await #expect(throws: ModelServingClient.ServerError.self) { try await client.chat([]) }
    await #expect(throws: ModelServingClient.ServerError.self) { try await client.speech("Hello", speed: 3) }
    await #expect(throws: ModelServingClient.ServerError.self) { try await client.transcribe(Data([1]), fileExtension: "../") }
    do {
        try await client.streamTranscription(Data([1])) { _ in Issue.record("Unexpected chunk") }
        Issue.record("Expected missing model")
    } catch let error as ModelServingClient.ServerError {
        #expect(error.status == 503)
    }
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
}

private let fixtures = Bundle.module.resourceURL!.appending(path: "Fixtures")

private let liveInstall = ProcessInfo.processInfo.environment["MODELSERVING_LIVE_INSTALL"] == "1"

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
#endif
