import AVFoundation
import ModelServingClient
import SwiftUI
import UniformTypeIdentifiers

@main
struct ModelLabApp: App {
    var body: some Scene {
        WindowGroup { ModelLab() }
    }
}

private enum DemoTask: CaseIterable {
    case transcription, speech, chat

    var model: LocalModel {
        switch self {
        case .transcription: .transcription
        case .speech: .speech
        case .chat: .chat
        }
    }

    var title: String {
        switch self {
        case .transcription: "Transcribe"
        case .speech: "Speak"
        case .chat: "Chat"
        }
    }

    var engine: String {
        switch self {
        case .transcription: "Whisper Base"
        case .speech: "Kokoro"
        case .chat: "Apple Foundation Models"
        }
    }
}

private struct ModelLab: View {
    private let client = ModelServingClient()
    @Environment(\.scenePhase) private var scene
    @State private var model = DemoTask.transcription
    @State private var status = ModelStatus.needsDownload
    @State private var text = ""
    @State private var output = ""
    @State private var notice: String?
    @State private var work: Task<Void, Never>?
    @State private var progress = ""
    @State private var importing = false
    @State private var recorder: AVAudioRecorder?
    @State private var player: AVAudioPlayer?
    @State private var audio: Data?
    @State private var ext = "wav"
    @State private var filename = ""
    @FocusState private var editing: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    Picker("Task", selection: $model) {
                        ForEach(DemoTask.allCases, id: \.self) {
                            Text($0.title).tag($0)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(work != nil || recorder != nil)

                    modelPanel

                    if status == .ready {
                        if model == .transcription {
                            audioInput
                        } else {
                            TextField(model == .chat ? "Ask a question" : "Enter English text", text: $text, axis: .vertical)
                                .lineLimit(4...10)
                                .focused($editing)
                                .padding()
                                .background(.background, in: .rect(cornerRadius: 18))
                                .disabled(work != nil)
                        }
                    }
                    controls
                    if let notice {
                        Label(notice, systemImage: "info.circle").foregroundStyle(.secondary).font(.callout)
                    }
                    if !output.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text(model == .chat ? "Answer" : "Transcript").font(.headline)
                                Spacer()
                                ShareLink(item: output) { Image(systemName: "square.and.arrow.up") }
                            }
                            Text(output).textSelection(.enabled)
                        }
                        .padding().background(.background, in: .rect(cornerRadius: 18))
                    }
                    Label("Inference runs on this iPhone", systemImage: "lock")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Model Lab")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("Model options", systemImage: "ellipsis") {
                        Button("Refresh availability", systemImage: "arrow.clockwise") { refresh() }
                        if model != .chat && status == .ready {
                            Button("Verify and repair files", systemImage: "checkmark.shield") {
                                run("Verifying files…") {
                                    try await client.prepare(model.model)
                                    notice = "Model files verified."
                                }
                            }
                        }
                    }
                    .disabled(work != nil || recorder != nil)
                }
            }
        }
        .tint(Color(red: 0.04, green: 0.49, blue: 0.44))
        .onChange(of: model, initial: true) {
            stopPlayback()
            editing = false
            text = model == .speech ? "Good morning. This voice runs entirely on your iPhone." : ""
            output = ""
            notice = nil
            refresh()
        }
        .onChange(of: scene) {
            if scene == .active { refresh() }
            if scene == .background {
                work?.cancel()
                if recorder != nil { finishRecording() }
                stopPlayback()
                Task { await client.unload() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            Task { await client.unload() }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio, .mpeg4Movie]) { result in
            do {
                let file = try result.get()
                let access = file.startAccessingSecurityScopedResource()
                defer { if access { file.stopAccessingSecurityScopedResource() } }
                try select(file)
            } catch { notice = error.localizedDescription }
        }
    }

    private var modelPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: model == .transcription ? "waveform" : model == .speech ? "speaker.wave.2" : "bubble.left.and.text.bubble.right")
                    .font(.title2)
                Spacer()
                Text(status == .ready ? "Ready" : status == .needsDownload ? "Download required" : "Unavailable")
                    .font(.caption.weight(.semibold))
                    .padding(.vertical, 6).padding(.horizontal, 12)
                    .background(.white.opacity(0.14), in: .capsule)
            }
            Text(model.engine).font(.title2.bold())
            Group {
                if case .unavailable(let reason) = status {
                    Text(reason)
                } else if model == .transcription {
                    Text("Turn a voice note or audio file into text. Supports multiple languages and recordings up to 25 MiB.")
                } else if model == .speech {
                    Text("Read English text aloud with the Heart voice.")
                } else {
                    Text("Send a single prompt and watch the answer appear as it’s generated.")
                }
            }
            .font(.subheadline).foregroundStyle(.white.opacity(0.86)).fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.white).padding(22)
        .background(LinearGradient(colors: [Color(red: 0.06, green: 0.19, blue: 0.24),
                                            Color(red: 0.05, green: 0.39, blue: 0.37)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing), in: .rect(cornerRadius: 24))
    }

    private var audioInput: some View {
        VStack(spacing: 14) {
            HStack {
                if recorder != nil {
                    Button("Stop recording", systemImage: "stop.fill") { finishRecording() }.tint(.red)
                } else {
                    Button("Record", systemImage: "mic") { startRecording() }
                    Button("Choose file", systemImage: "folder") { importing = true }
                }
            }
            .buttonStyle(.bordered).controlSize(.large).disabled(work != nil)
            if recorder == nil, let sample = Bundle.main.url(forResource: "Voice sample", withExtension: "m4a") {
                Button("Transcribe a sample", systemImage: "waveform.badge.play") {
                    do {
                        try select(sample)
                        infer()
                    } catch { notice = error.localizedDescription }
                }
                .disabled(work != nil)
            }
            if !filename.isEmpty && recorder == nil {
                Label(filename, systemImage: "waveform").lineLimit(2).font(.callout)
            }
        }
    }

    @ViewBuilder private var controls: some View {
        if let work {
            HStack {
                ProgressView()
                Text(progress).font(.callout)
                Spacer()
                Button("Cancel", role: .cancel) { work.cancel() }
            }
        } else if status == .needsDownload {
            Button {
                run("Downloading and verifying…") { try await client.prepare(model.model) }
            } label: {
                Label("Download · \(model == .speech ? "342" : "149") MB", systemImage: "arrow.down.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            Text("The first download comes from \(model == .speech ? "GitHub" : "Hugging Face"). After that, you can use this model offline.")
                .font(.footnote).foregroundStyle(.secondary)
        } else if status == .ready {
            Button {
                infer()
            } label: {
                Text(model == .chat ? "Send" : model.title).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .disabled(model == .transcription ? audio == nil || recorder != nil : text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let player {
                HStack {
                    Button("Replay", systemImage: "play.fill") { player.currentTime = 0; player.play() }
                    Button("Stop", systemImage: "stop.fill") { stopPlayback() }
                }
            }
        }
    }

    private func refresh() { status = client.status(model.model) }

    private func run(_ label: String, action: @escaping @MainActor () async throws -> Void) {
        editing = false
        notice = nil
        progress = label
        work = Task {
            defer { work = nil; refresh() }
            do { try await action() }
            catch { notice = Task.isCancelled ? "Cancelled" : error.localizedDescription }
        }
    }

    private func infer() {
        output = ""
        stopPlayback()
        run("Running \(model.engine)…") {
            switch model {
            case .chat:
                try await client.streamChat([.init("user", text)]) { output += $0 }
            case .speech:
                let wav = try await client.speech(text)
                try Task.checkCancellation()
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback)
                let playback = try AVAudioPlayer(data: wav)
                guard playback.play() else { throw URLError(.cannotDecodeContentData) }
                player = playback
            case .transcription:
                guard let audio else { return }
                try await client.streamTranscription(audio, fileExtension: ext) { output += $0 }
                if output.isEmpty { notice = "No speech detected." }
            }
        }
    }

    private func select(_ file: URL) throws {
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 25 << 20 else { throw URLError(.dataLengthExceedsMaximum) }
        audio = try Data(contentsOf: file)
        ext = file.pathExtension
        filename = file.lastPathComponent
        output = ""
        notice = nil
    }

    private func startRecording() {
        run("Checking microphone…") {
            guard await AVAudioApplication.requestRecordPermission() else {
                notice = "Allow microphone access in Settings or choose an audio file."
                return
            }
            try Task.checkCancellation()
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record)
            try session.setActive(true)
            let url = URL.temporaryDirectory.appending(path: "Voice note.m4a")
            defer {
                if recorder == nil {
                    try? session.setActive(false, options: .notifyOthersOnDeactivation)
                    try? FileManager.default.removeItem(at: url)
                }
            }
            let mic = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1
            ])
            guard mic.record() else { throw URLError(.cannotCreateFile) }
            output = ""
            recorder = mic
        }
    }

    private func finishRecording() {
        guard let mic = recorder else { return }
        mic.stop()
        recorder = nil
        defer { try? FileManager.default.removeItem(at: mic.url) }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        do { try select(mic.url) } catch { notice = error.localizedDescription }
    }

    private func stopPlayback() {
        guard let player else { return }
        player.stop()
        self.player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
