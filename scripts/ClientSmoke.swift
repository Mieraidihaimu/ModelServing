import Foundation

@main
enum ClientSmoke {
    static func main() async throws {
        let client = ModelServingClient(
            port: UInt16(CommandLine.arguments[1])!,
            token: ProcessInfo.processInfo.environment["MODELSERVING_API_KEY"]
        )
        let audio = try await client.speech("A red apple is on the table.")
        let text = try await client.transcribe(audio, language: "en")
        guard text.localizedCaseInsensitiveContains("apple") else { throw URLError(.cannotDecodeContentData) }
        print(text)
        try await verifyTimings(client)
        let answer = try await client.chat([
            .init("user", "Remember this sentence. \(text)"),
            .init("assistant", "Okay."),
            .init("user", "What color is the apple? Answer in one word.")
        ])
        print(answer)
        guard answer.localizedCaseInsensitiveContains("red") else { throw URLError(.cannotParseResponse) }

        var chat = ""
        try await client.streamChat([.init("user", "What is the capital of France? Answer in one word.")]) {
            chat += $0
        }
        guard chat.localizedCaseInsensitiveContains("Paris") else { throw URLError(.cannotParseResponse) }
        var chunks = 0
        try await client.streamSpeech("A red apple is on the table. The table is made of wood.") { pcm in
            guard !pcm.isEmpty, pcm.count.isMultiple(of: 2) else { throw URLError(.cannotDecodeContentData) }
            chunks += 1
        }
        guard chunks > 1 else { throw URLError(.cannotDecodeContentData) }
        var transcript = ""
        try await client.streamTranscription(audio, language: "en") { transcript += $0 }
        guard transcript.localizedCaseInsensitiveContains("apple") else { throw URLError(.cannotParseResponse) }
        print("Streamed chat \(chat), \(chunks) PCM chunks, transcript \(transcript)")
        do {
            try await client.streamSpeech("Test", voice: "unknown") { _ in throw URLError(.badServerResponse) }
            throw URLError(.badServerResponse)
        } catch let error as ModelServingClient.ServerError where error.status == 400 {}
    }

    private static func verifyTimings(_ client: ModelServingClient) async throws {
        let recording = try Data(contentsOf: URL(filePath: CommandLine.arguments[2]))
        let take = try await client.transcribeDetailed(recording, language: "en")
        let apples = take.words.filter { $0.text.lowercased().hasPrefix("apple") }
        guard abs(take.duration - 4.1) < 0.001, !take.segments.isEmpty, apples.count == 2,
              let first = apples[0].start, let second = apples[1].start, first > 1.9, second > first,
              apples.allSatisfy({ $0.probability.map { (0...1).contains($0) } == true }) else {
            throw URLError(.cannotParseResponse)
        }

        let reference = try await client.speechDetailed("The meeting starts at noon.")
        let aligned = try await client.transcribeDetailed(reference.audio, language: "en")
        guard abs(aligned.duration - reference.duration) < 0.001,
              aligned.words.contains(where: { $0.text.lowercased().hasPrefix("noon") && $0.start != nil && $0.end != nil }) else {
            throw URLError(.cannotParseResponse)
        }

        // The first phrase of the extended request ends at the same word as the standalone prefix.
        let prefix = Array(repeating: "The red apple is on the table.", count: 7).joined(separator: " ")
        let firstPhrase = try await client.speechDetailed(prefix, speed: 1.25)
        let whole = try await client.speechDetailed(prefix + " Zebra crossing.", speed: 1.25)
        guard let zebra = whole.words.first(where: { $0.text == "Zebra" }),
              let start = zebra.start, let end = zebra.end,
              firstPhrase.duration <= start, start < end, end <= whole.duration,
              whole.audio.count > firstPhrase.audio.count else {
            throw URLError(.cannotParseResponse)
        }
        print("Verified detailed Whisper and Kokoro timings")
    }
}
