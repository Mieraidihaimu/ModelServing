#if os(iOS)
import CryptoKit
import Foundation

public enum LocalModel: String, CaseIterable, Sendable {
    case speech = "kokoro"
    case transcription = "whisper-1"
    case phonemes = "huper"
    case chat = "apple-foundation"
}

public enum ModelStatus: Equatable, Sendable {
    case ready
    case needsDownload
    case unavailable(String)
}

struct ModelStore: Sendable {
    typealias Failure = ModelServingClient.ServerError
    let root: URL
    static let speechAssetSizes: [String: Int64] = [
        "kokoro-v1_0.safetensors": 327_115_152,
        "voices.npz": 14_629_684,
    ]
    static let speechDownloadSize = speechAssetSizes.values.reduce(0, +)

    func directory(_ model: LocalModel) -> URL {
        root.appending(path: model.rawValue, directoryHint: .isDirectory)
    }

    struct Asset: Sendable {
        let path: String
        let checksum: String
        let source: URL

        init(path: String, checksum: String, model: LocalModel) throws {
            self.path = path
            self.checksum = checksum
            let kokoro = "mlalma/KokoroTestApp/9dcd3b06468a3c1ecee6d09a33ca687c8e708566/Resources"
            let remote: String
            switch (model, path) {
            case (.phonemes, _):
                let revision = "eb0268f46c409c0e65c493d2c4c946c37cea6364"
                remote = "https://huggingface.co/BarrySong/HuPER-CoreML/resolve/\(revision)/\(path)"
            case (_, "kokoro-v1_0.safetensors"):
                remote = "https://media.githubusercontent.com/media/\(kokoro)/\(path)"
            case (_, "voices.npz"):
                remote = "https://raw.githubusercontent.com/\(kokoro)/\(path)"
            default:
                let parts = path.split(separator: "/", maxSplits: 2)
                guard parts.count == 3 else { throw Failure(status: 500, message: "Invalid model manifest.") }
                let revision = parts[0] == "openai" ? "e37978b90ca9030d5170a5c07aadb050351a65bb" : "0f63a7800b00dd0226abd051b906c246e1907482"
                remote = "https://huggingface.co/\(parts[0])/\(parts[1])/resolve/\(revision)/\(parts[2])"
            }
            guard let url = URL(string: remote) else { throw URLError(.badURL) }
            source = url
        }

        func matches(_ file: URL) throws -> Bool {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var hash = SHA256()
            while let bytes = try handle.read(upToCount: 1 << 20), !bytes.isEmpty {
                try Task.checkCancellation()
                hash.update(data: bytes)
            }
            return hash.finalize().map { String(format: "%02x", $0) }.joined() == checksum
        }
    }

    func assets(_ model: LocalModel) throws -> [Asset] {
        guard model != .chat else { return [] }
        let manifest = model == .phonemes ? "HuPER" : "Models"
        guard let file = Bundle.module.url(forResource: manifest, withExtension: "sha256") else {
            throw Failure(status: 500, message: "Missing model manifest.")
        }
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        return try lines.compactMap { line in
            let parts = line.split(separator: " ")
            guard parts.count == 2 else { throw Failure(status: 500, message: "Invalid model manifest.") }
            guard model == .phonemes || parts[1].contains("/") == (model == .transcription) else { return nil }
            return try Asset(path: String(parts[1]), checksum: String(parts[0]), model: model)
        }
    }

    func installed(_ model: LocalModel) throws -> Bool {
        try assets(model).allSatisfy { FileManager.default.isReadableFile(atPath: directory(model).appending(path: $0.path).path) }
    }

    func verify(_ model: LocalModel) throws {
        for asset in try assets(model) {
            let file = directory(model).appending(path: asset.path)
            guard FileManager.default.isReadableFile(atPath: file.path), try asset.matches(file) else {
                throw Failure(status: 503, message: "Missing or damaged \(model.rawValue) files. Run prepare again.")
            }
        }
    }

    /// Only publish verified files. Interrupted installs resume at the next missing file.
    func install(_ model: LocalModel, download: @Sendable (URL) async throws -> URL) async throws {
        try await install(model, migratingFrom: nil, progress: nil) { url, _ in try await download(url) }
    }

    func install(_ model: LocalModel, migratingFrom source: URL?, progress: (@Sendable (Int64) -> Void)?,
                 download: @Sendable (URL, @escaping @Sendable (Int64) -> Void) async throws -> URL) async throws {
        let manager = FileManager.default
        var folder = directory(model)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        var completed: Int64 = 0
        progress?(0)
        for asset in try assets(model) {
            try Task.checkCancellation()
            let file = folder.appending(path: asset.path)
            let size = Self.speechAssetSizes[asset.path] ?? 0
            let prior = completed
            completed += size
            if manager.fileExists(atPath: file.path), try asset.matches(file) {
                progress?(completed)
                continue
            }
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let temp: URL
            if let source {
                let original = source.appending(path: asset.path).resolvingSymlinksInPath()
                guard (try? original.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                      manager.isReadableFile(atPath: original.path) else {
                    throw Failure(status: 422, message: "Missing \(asset.path) in the existing Kokoro installation.")
                }
                let staging = file.deletingLastPathComponent().appending(path: ".\(UUID()).partial")
                do { try manager.copyItem(at: original, to: staging) }
                catch {
                    try? manager.removeItem(at: staging)
                    throw error
                }
                temp = staging
            } else {
                temp = try await download(asset.source) { bytes in
                    progress?(prior + min(max(bytes, 0), max(size - 1, 0)))
                }
            }
            defer { try? manager.removeItem(at: temp) }
            guard try asset.matches(temp) else {
                if source != nil {
                    throw Failure(status: 422, message: "Checksum mismatch for \(asset.path) in the existing Kokoro installation.")
                }
                throw Failure(status: 502, message: "Checksum mismatch for \(asset.path). Retry the download.")
            }
            try Task.checkCancellation()
            // Atomic replacement also handles a second app installing to the same group.
            if rename(temp.path, file.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            progress?(completed)
        }
    }
}
#endif
