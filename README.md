# ModelServing

ModelServing gives native Swift apps one client for speech synthesis, transcription, phoneme recognition and chat. On iPhone the models run in your app. On Mac the client talks to a local daemon that keeps one Swift worker per active model.

## Try it on iPhone (iOS 27+)

Open [ModelLab.xcodeproj](Demo/ModelLab.xcodeproj) in Xcode 27 with the Metal toolchain installed. Select **ModelLab** and run on an iPhone or iPhone simulator. For a physical device, choose your signing team and a unique bundle identifier. No Mac daemon, API key, sibling project or preinstalled model files are required.

- **Transcribe** downloads Whisper Base (about 149 MB). Tap **Transcribe a sample** to try a short Kokoro-generated recording, record a voice note or choose an audio file. This also works on the simulator using the CPU.
- **Speak** downloads Kokoro and its voices (about 342 MB). Use a physical iPhone for MLX. The sample plays the completed WAV.
- **Chat** streams one answer using the on-device Apple Foundation Model. Availability depends on hardware, settings and model readiness. The other features work independently.

### Add to an iOS app

In Xcode, choose **File → Add Package Dependencies → Add Local** and select the repository root. Link **ModelServingClient**. The SDK supports iOS 18 and later. Apple Intelligence chat requires iOS 26 or later. The smaller package in `Client/` is for Mac-only HTTP clients. Add a microphone usage description only if your app records audio.

```swift
import ModelServingClient

let client = ModelServingClient()

// In your download button action, after showing the size to the user.
try await client.prepare(.transcription)

// Later, with a recording from your app.
let text = try await client.transcribe(recording, fileExtension: "m4a")
```

Use `client.status(.speech)`, `client.status(.transcription)` or `client.status(.chat)` to show `.ready`, `.needsDownload` or `.unavailable(reason)`. Call `prepare(.speech)` to install Kokoro. Apple manages chat. The [buffered and streaming examples](#use-from-a-swift-app) work on both platforms. The iOS SDK links both speech engines even when only one set of weights is installed.

### Install or reuse Kokoro voices on iOS

Show `ModelServingClient.speechDownloadSize` before a clean install. `prepareSpeech` reports bytes as the download advances and finishes after the files pass SHA-256 verification. Its callback is `@Sendable`. Dispatch UI updates to the main actor.

```swift
try await client.prepareSpeech { progress in
    print("\(progress.completedBytes) of \(progress.totalBytes) bytes")
}
let available = try client.speechVoices()
let voice = savedVoice.flatMap { available.contains($0) ? $0 : nil } ?? "af_heart"
let clip = try await client.speechDetailed("Read this aloud.", voice: voice)
```

To reuse PageHum's pinned `kokoro-v1_0.safetensors` and `voices.npz`, pass their existing directory to `try await client.prepareSpeech(migratingFrom: existingDirectory)`. This can be PageHum's `Application Support/KokoroModel` directory or its bundle resources. ModelServing verifies each file before publishing a copy and leaves the source files in place. An invalid or missing source file fails the migration. Retry with a valid source, or call `prepareSpeech()` for a download.

### Storage and lifecycle

- Downloads use pinned GitHub and Hugging Face revisions. The installer checks SHA-256 before publishing each file, skips verified files on retry and excludes the model directories from backup. A cold load checks the hashes again. Run `prepare` again to repair corrupt files. The default location is Application Support/ModelServing, with subfolders `kokoro`, `whisper-1` and `huper`. Their contents match the Mac asset layouts below.
- To reuse downloaded weights across apps on the same development team, enable the same App Group in each target. Pass a dedicated subdirectory of `FileManager.default.containerURL(forSecurityApplicationGroupIdentifier:)` to `ModelServingClient(modelsDirectory:)`. Handle a missing entitlement before constructing the client. The demo uses app-private storage. Model instances stay in their own processes.
- The iOS runtime processes requests one at a time across clients and queues overlapping requests in arrival order. Cancel a waiting task to remove it from the queue. Call `await client.unload()` on memory warnings or when finished. An unload during inference releases the cached model when the active request finishes.
- Cancel playback and offline synthesis tasks when the app begins resigning active. Call `ModelServingClient.suspendSpeechAndDrain()` synchronously from the main-actor `willResignActive` callback to pause new Kokoro GPU work and drain the active phrase before suspension. Call `ModelServingClient.resumeSpeech()` when the app becomes active. The other embedded engines also require an active app.
- Streaming uses the engine's callbacks and delivers chunks in order. Consume them promptly because the iOS bridge buffers pending chunks. Transcription accepts a complete recording, up to 25 MiB and 30 minutes. The SDK deletes its temporary copy after inference. This POC has no background execution entitlement, always-on iPhone server or remote offloading.

### Verify on the simulator

Run from the repository root, substituting an installed iPhone simulator name if needed.

```sh
xcodebuild -scheme ModelServing-Package -destination 'platform=iOS Simulator,name=iPhone 18 Pro' CODE_SIGNING_ALLOWED=NO test
```

The tests cover input validation, model availability, download and migration integrity, and WAV decoding. The offline Whisper test also checks overlapping requests and alignment on the included 16 kHz mono repeated-word fixture. Populate the ignored model fixtures before running the Whisper and HuPER integration tests. Use the model directories from the Mac daemon configuration.

```sh
fixtures=Tests/ModelServingTests/Fixtures
ditto "$WHISPER_DIR" "$fixtures/whisper-1"
ditto "$HUPER_DIR" "$fixtures/huper"
cp "Demo/ModelLab/Voice sample.m4a" "$fixtures/sample.m4a"
```

To test a fresh download instead of supplying local weights, copy only the sample file as above and prefix the test command with `TEST_RUNNER_MODELSERVING_LIVE_INSTALL=1`. This opt-in test downloads about 149 MB into a temporary directory.

Set `TEST_RUNNER_MODELSERVING_KOKORO_FIXTURE` to an absolute directory with the pinned Kokoro files to exercise the verified migration and voice catalog in the simulator.

## Run on macOS

The Go router listens on `127.0.0.1:11435` and handles HTTP, request limits, process lifetime and macOS memory pressure. Only the workers link the inference libraries.

Use Apple Silicon, macOS 15 or later, Go 1.23+ with cgo, and Xcode with the Metal toolchain. The build was tested with Xcode 27. Chat requires macOS 26 or later with Apple Intelligence and its on-device model installed.

```sh
cd ~/Documents/Projects/ModelServing
make build                          # skip if .build/bin is already populated
make start                          # run in the background
curl -s http://127.0.0.1:11435/health
make stop
```

The background helper writes `.build/daemon.log` and tracks its own PID. It does not install a login item. Stop the daemon before rebuilding. For custom limits or ports, run the executable in the foreground and stop it with Ctrl-C.

```sh
.build/bin/modelserving -port 11435 -resident 2 -idle 5m -timeout 3m
```

The server binds only to IPv4 loopback. By default, any local process can use it. Set `MODELSERVING_API_KEY` before starting to require `Authorization: Bearer <key>` on every route. Requests with browser Origin headers or non-local Host headers are rejected. The examples below assume no key is configured. Request bodies and transcripts are excluded from daemon logs. Audio uploads use temporary files removed when the request ends.

## Mac model files

Use absolute paths for overrides, set before starting. Keep the frameworks and resource bundles beside both executables when moving the build. Paths starting with `../` are relative to the ModelServing checkout.

| Variable | Default directory | Required contents |
| --- | --- | --- |
| `KOKORO_DIR` | `~/Library/Application Support/ModelServing/kokoro` | `kokoro-v1_0.safetensors` and `voices.npz` |
| `WHISPER_DIR` | `../audio-capture/build/Audio Capture.app/Contents/Resources/WhisperKit/models` | `argmaxinc/whisperkit-coreml/openai_whisper-base/` and `openai/whisper-base/` |
| `HUPER_DIR` | `../VocalCoach/Sources/Articulate/Models/HuPER` | `HuPER.mlmodelc/`, `vocab.json` and `added_tokens.json` |

Set `KOKORO_DIR` to reuse an existing installation in another location. Development builds also look in `../PageHum/Resources` if the default directory has no complete installation.

### Embed Kokoro on macOS or iOS

Link the **ModelServingSpeech** product from the repository root for Apple Silicon macOS 15+ or physical iOS 18+ targets. This product can be used by a standalone Swift CLI. Pass the directory that already contains your Kokoro weights and voice archive.

```swift
import ModelServingSpeech

let engine = try await KokoroSpeechEngine.load(directory: kokoroDirectory)
let voices = engine.voices
let clip = try await engine.synthesize("The meeting starts at noon.", voice: "af_heart")
```

Keep the engine alive across requests. Concurrent callers share the serial Kokoro GPU queue and can save the returned `clip.audio` and `clip.words` together. On iOS, call `KokoroSpeechEngine.suspendAndDrain()` when the app begins resigning active and `KokoroSpeechEngine.resume()` when it becomes active. Use `KokoroSpeechEngine.voiceIDs(in:)` to read voice IDs from the archive before loading the model.

Whisper Base needs the compiled encoder, decoder and mel spectrogram models plus local tokenizer files. The worker sets `download: false` for the model and checks for `tokenizer.json` and `tokenizer_config.json`. WhisperKit may try its upstream tokenizer fallback if local parsing fails. To make the service independent of the apps' build directories, point these variables at a stable copy of the same assets before removing app resources. Apple manages the system language model separately.

VocalCoach's `Scripts/install-model.sh` installs the Mac HuPER assets. On iOS, use `client.status(.phonemes)` and call `try await client.prepare(.phonemes)` after the user approves the roughly 317 MB download. Both platforms use the same pinned [HuPER Core ML conversion](https://huggingface.co/BarrySong/HuPER-CoreML).

## OpenAI-compatible subset

Set an OpenAI client's base URL to `http://127.0.0.1:11435/v1`. Use any nonempty key for SDKs requiring one when authentication is disabled. `GET /v1/models` lists the configured IDs without loading weights. `GET /health` reports capacity, pressure, per-model state and successful worker loads since startup. A cold model may still need its assets installed.

```sh
api=http://127.0.0.1:11435/v1

curl -fsS "$api/audio/speech" --json '{
  "model":"kokoro", "input":"The red apple is on the table.",
  "voice":"af_heart", "response_format":"wav"
}' -o /tmp/modelserving-example.wav

curl -fsS "$api/audio/transcriptions" -F model=whisper-1 \
  -F file=@/tmp/modelserving-example.wav -F language=en

curl -fsS "$api/chat/completions" --json '{
  "model":"apple-foundation",
  "messages":[{"role":"user","content":"Suggest a title for a story about a red apple."}],
  "max_completion_tokens":64
}'
```

- **Speech** accepts English text up to 4,096 characters. Use a Kokoro voice ID and speed from 0.5 to 2. The default voice and `alloy` select `af_heart`. The `tts-1` alias shares the Kokoro worker. Output is WAV by default or raw `pcm`, both signed 16-bit mono at 24 kHz. Use `verbose_json` to include word timings. Select WAV explicitly in SDKs that default to MP3.
- **Transcription** accepts one multipart audio upload up to 25 MiB and 30 minutes. Use WAV, M4A, MP3, MP4, AAC, FLAC, AIFF or CAF audio readable by AVFoundation. Choose `json` (default), `text` or `verbose_json` for `response_format`. The `whisper-1` ID selects local multilingual Whisper Base.
- **Chat** uses Apple's on-device Foundation Models backend. Each request creates a fresh session from the supplied history. Provide plain-text user and assistant messages ending in a user prompt, optionally preceded by one system or developer message. Supports temperature and either token limit field. The model's own context window applies. Tool calls and token accounting are outside this subset.

## Get word and segment timings

On iOS and in the macOS HTTP client, call the buffered Swift methods to opt into timing.

```swift
let take = try await client.transcribeDetailed(recording, fileExtension: "m4a", language: "en")
let reference = try await client.speechDetailed("The meeting starts at noon.")
let referenceTranscript = try await client.transcribeDetailed(reference.audio, language: "en")
```

`transcribeDetailed` returns `text`, `duration`, `segments` and a flat `words` array. Segment and word entries carry `text`, `start` and `end`. The model's alignment probability is available on each word as `probability`. Times are seconds from the first audio frame, including any leading silence. The arrays retain transcription order and each occurrence of a repeated word. A segment's `words` is `nil` when WhisperKit supplies no word alignment. Missing time bounds are `nil`.

`speechDetailed` returns the same kind of WAV as `speech`, plus `duration` and Kokoro's ordered `words` with `text`, `start` and `end`. The array includes Kokoro's punctuation tokens. Offsets include preceding phrases and reflect the requested synthesis speed, so they can be stored with the clip for playback or highlighting. Tokens without bounds have `nil` times.

Request the same results directly from the macOS HTTP API with `response_format=verbose_json`.

```sh
curl -fsS "$api/audio/transcriptions" -F model=whisper-1 -F language=en \
  -F response_format=verbose_json -F file=@take.wav

curl -fsS "$api/audio/speech" --json '{
  "model":"kokoro", "input":"The meeting starts at noon.",
  "voice":"af_heart", "response_format":"verbose_json"
}'
```

The HTTP speech result encodes `audio` as a base64 WAV. The JSON responses use `null` for unavailable time bounds or segment alignments. `verbose_json` is a buffered format. Use the default formats for streaming.

## Recognize phonemes with HuPER

ModelServing's `POST /v1/audio/phonemes` accepts the same multipart audio formats and 25 MiB limit as transcription. HuPER accepts up to 30 seconds of input at up to 192 kHz and eight channels, with up to 20 seconds after trimming leading and trailing silence. It downmixes to mono, resamples to 16 kHz and normalizes the waveform. Preprocessing matches VocalCoach for mono recordings.

```sh
curl -fsS http://127.0.0.1:11435/v1/audio/phonemes \
  -F model=huper -F file=@take.wav
```

The endpoint returns a single JSON object with `rows`, `tokens` and `blank_tokens`. Each row is a frame of log probabilities for the processed clip. `tokens` maps phoneme symbols to column indices, and `blank_tokens` lists the columns to treat as blanks when decoding or aligning.

VocalCoach can pass its recorded mono samples directly to the Swift SDK and construct its existing `PhoneEvidence` for pronunciation scoring.

```swift
let evidence = try await client.phonemes(samples: clip.samples, sampleRate: clip.sampleRate)
let phones = PhoneEvidence(rows: evidence.rows, tokens: evidence.tokens, blankTokens: evidence.blankTokens)
```

For encoded recordings, call `client.phonemes(recording, fileExtension: "m4a")` to get the same result shape.

## Stream output

Use `stream: true` for chat or speech and a multipart `stream=true` field for transcription. The original buffered responses remain the default. Use `curl -N` to see chunks as they arrive.

```sh
api=http://127.0.0.1:11435/v1

curl -NfsS "$api/chat/completions" --json '{
  "model":"apple-foundation", "stream":true,
  "messages":[{"role":"user","content":"Write a short story about a red apple."}]
}'

curl -NfsS "$api/audio/speech" --json '{
  "model":"kokoro", "stream":true, "response_format":"pcm",
  "input":"The first sentence plays as soon as it is ready. This one follows."
}' -o /tmp/modelserving-example.pcm

curl -NfsS "$api/audio/transcriptions" -F model=whisper-1 -F stream=true \
  -F file=@/tmp/modelserving-example.wav -F language=en
```

- **Chat** returns server-sent events (SSE). Append `choices[0].delta.content` from each `chat.completion.chunk`. The first delta includes the assistant role. A successful stream ends with `finish_reason: "stop"` and `data: [DONE]`.
- **Speech** returns headerless PCM by default when streaming. Feed the bytes to a 24 kHz mono signed 16-bit little-endian player. Kokoro synthesizes one phrase at a time, so playback can start before the whole input is ready. Phrase boundaries may affect prosody. WAV needs a final byte count and is only available with buffered requests.
- **Speech over SSE** is available with `"stream_format":"sse"`. Decode the base64 `audio` field of each `speech.audio.delta` as PCM and expect `speech.audio.done` at the end. Setting `stream_format` to `sse` or `audio` (raw PCM) enables streaming on its own.
- **Transcription** receives the complete upload first. Whisper emits `transcript.text.delta` SSE events with a `delta` string as it commits segments. A short recording may produce a single delta. The final `transcript.text.done` contains the full `text`. Use the default JSON format when streaming.

Before the first chunk, errors use the regular JSON body and HTTP status. After streaming starts, an SSE error contains an `error` object and ends the stream without a success marker. Treat a missing terminal event or an interrupted raw PCM transfer as incomplete. Closing the connection cancels ongoing inference.

## Use from a Swift app

Add the local Swift package in `Client/` to the macOS target and link `ModelServingClient`. Sandboxed clients need outgoing network access. The package uses only Foundation.

```swift
import ModelServingClient

let client = ModelServingClient() // pass token: if configured
let wav = try await client.speech("The meeting starts at noon.")
let text = try await client.transcribe(wav, language: "en")
let answer = try await client.chat([
    .init("system", "Extract the time."),
    .init("user", text)
])
```

On Mac, each streaming method awaits your callback before reading the next event. Cancel the calling task or throw from the callback to stop early.

```swift
try await client.streamChat([.init("user", "Tell me a story.")]) { delta in
    print(delta, terminator: "")
}

try await client.streamSpeech("First sentence. Second sentence.") { pcm in
    // Queue these samples for playback in your audio engine.
    print("Received \(pcm.count / 2) samples")
}

try await client.streamTranscription(wav, language: "en") { delta in
    print(delta, terminator: "")
}
```

## Mac worker lifecycle

- The first request reserves a slot before initializing the model. Other requests for that model wait. Different models can run concurrently. Up to 16 requests can be active or waiting. The default request deadline is five minutes.
- The default limit is three resident workers. When a new model needs a slot, the least recently used idle worker exits. Idle workers expire after ten minutes by default, checked at most a minute apart.
- A macOS memory-pressure warning reduces capacity to one. Critical pressure rejects inference with HTTP 503, releases idle workers and retires busy workers after their current requests. Normal pressure restores the configured limit. Worker exit releases process-owned MLX and Core ML resources. macOS controls residency of Apple's system model.
- Workers exchange newline-delimited JSON over private pipes. Streaming holds the same worker reservation through zero or more text or binary `chunk` frames and one terminal `done` or `error` reply. The router flushes each chunk before reading the next one. A canceled or timed-out call discards the affected worker. The next request can load a clean instance. Missing assets produce a model-specific 503. A broken worker transport produces 502.

## Verify on Mac

`make test` runs the Go race detector with isolated test workers. `make smoke` builds both executables and runs buffered and streaming chat, synthesis and transcription on a temporary authenticated server. It checks alignment on the 16 kHz mono fixture with leading silence and a repeated word, alignment on a 24 kHz Kokoro WAV, and synthesis offsets across phrases at a custom speed. It also checks that each worker loads once. Set `SMOKE_PORT` to change the test port from 21435.
