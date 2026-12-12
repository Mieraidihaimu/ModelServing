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
    }
}
