#if os(iOS)
import Foundation

/// One cache and one active request for the process, even while the actor suspends.
package actor LocalRuntime {
    package static let shared = LocalRuntime()
    private var busy = false
    private var cached: (model: String, directory: URL, infer: Infer)?
    private var discardAfterRun = false
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    package func unload() {
        if busy {
            discardAfterRun = true
        } else {
            cached = nil
        }
    }

    package func run(_ request: Request, model: String, directory: URL,
                     verify: @Sendable () throws -> Void, emit: Emit?) async throws -> Reply {
        try await acquire()
        defer { release() }
        try await checkActive()
        let infer: Infer
        if model == "apple-foundation" {
            infer = try await loadEngine(model, directory: directory)
        } else if let cached, cached.model == model, cached.directory == directory {
            infer = cached.infer
        } else {
            cached = nil
            try verify()
            try await checkActive()
            infer = try await loadEngine(model, directory: directory)
            cached = (model, directory, infer)
        }
        try await checkActive()
        let result = try await infer(request, emit)
        try Task.checkCancellation()
        return result
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if !busy {
            busy = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiting.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        if let index = waiting.firstIndex(where: { $0.id == id }) {
            waiting.remove(at: index).continuation.resume(throwing: CancellationError())
        }
    }

    private func release() {
        if discardAfterRun {
            cached = nil
            discardAfterRun = false
        }
        if waiting.isEmpty {
            busy = false
        } else {
            waiting.removeFirst().continuation.resume()
        }
    }
}
#endif
