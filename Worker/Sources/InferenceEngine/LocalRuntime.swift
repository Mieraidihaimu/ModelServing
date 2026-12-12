#if os(iOS)
import Foundation

/// One cache for the whole process. The busy check also protects WhisperKit's mutable
/// segment callback while the actor is suspended in a model load or inference call.
package actor LocalRuntime {
    package static let shared = LocalRuntime()
    private var busy = false
    private var cached: (directory: URL, infer: Infer)?
    private var discardAfterRun = false

    package func unload() {
        if busy {
            discardAfterRun = true
        } else {
            cached = nil
        }
    }

    package func run(_ request: Request, directory: URL,
                     verify: @Sendable () throws -> Void, emit: Emit?) async throws -> Reply {
        guard !busy else { throw Failure("Another request is running. Try again when it finishes.") }
        busy = true
        defer {
            busy = false
            if discardAfterRun {
                cached = nil
                discardAfterRun = false
            }
        }
        try await checkActive()
        let infer: Infer
        if request.messages != nil {
            infer = try chat()
        } else if let cached, cached.directory == directory {
            infer = cached.infer
        } else {
            cached = nil
            try verify()
            try await checkActive()
            if request.input != nil {
                infer = try await onSpeechQueue { try speech(directory: directory) }
            } else {
                infer = try await whisper(directory: directory)
            }
            cached = (directory, infer)
        }
        try await checkActive()
        let result = try await infer(request, emit)
        try Task.checkCancellation()
        return result
    }
}
#endif
