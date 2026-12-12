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
}
