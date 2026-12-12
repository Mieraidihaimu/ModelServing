import Foundation
import InferenceEngine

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
