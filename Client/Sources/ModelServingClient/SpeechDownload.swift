#if os(iOS)
import Foundation

/// One delegate per file. URLSession's serial delegate queue owns the download result.
final class SpeechDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let progress: @Sendable (Int64) -> Void
    private let location = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var completion: Result<URL, Error>?
    private var result: Result<URL, Error>?
    private var lastReported: Int64 = 0

    init(progress: @escaping @Sendable (Int64) -> Void) {
        self.progress = progress
    }

    func download(from url: URL) async throws -> URL {
        try Task.checkCancellation()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 30 * 60
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                let completed: Result<URL, Error>? = lock.withLock {
                    if let completion { return completion }
                    self.continuation = continuation
                    return nil
                }
                if let completed {
                    continuation.resume(with: completed)
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesWritten - lastReported >= 1 << 20 else { return }
        lastReported = totalBytesWritten
        progress(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo file: URL) {
        result = Result {
            guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else {
                throw URLError(.badServerResponse)
            }
            try FileManager.default.moveItem(at: file, to: location)
            return location
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let outcome: Result<URL, Error>
        if let error {
            try? FileManager.default.removeItem(at: location)
            outcome = .failure(error)
        } else {
            outcome = result ?? .failure(URLError(.cannotCreateFile))
        }
        let continuation = lock.withLock {
            completion = outcome
            let pending = self.continuation
            self.continuation = nil
            return pending
        }
        continuation?.resume(with: outcome)
    }
}
#endif
