package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
)

type streamingWorker struct {
	fakeWorker
	stream func(context.Context, request, emitChunk) (reply, error)
}

func (w *streamingWorker) call(ctx context.Context, req request, emit emitChunk) (reply, error) {
	if emit == nil {
		return w.fakeWorker.call(ctx, req, emit)
	}
	return w.stream(ctx, req, emit)
}

func streamAPI(t *testing.T, stream func(context.Context, request, emitChunk) (reply, error)) *api {
	t.Helper()
	a := testAPI(t, nil)
	a.pool.start = func(context.Context, string) (worker, error) {
		return &streamingWorker{stream: stream}, nil
	}
	return a
}

const chatStream = `{"model":"apple-foundation","messages":[{"role":"user","content":"test"}],"stream":true}`

func TestChatFlushesDuringInference(t *testing.T) {
	w := httptest.NewRecorder()
	a := streamAPI(t, func(ctx context.Context, q request, emit emitChunk) (reply, error) {
		if !q.Stream || len(q.Messages) != 1 {
			t.Fatal("missing streaming prompt")
		}
		if err := emit(chunk{Text: "Hi\n"}); err != nil {
			t.Fatal(err)
		}
		if !w.Flushed || !strings.Contains(w.Body.String(), `"content":"Hi\n"`) || strings.Contains(w.Body.String(), "[DONE]") {
			t.Fatalf("first delta not delivered during inference: %s", w.Body)
		}
		return readReply(ctx, json.NewDecoder(strings.NewReader(`{"chunk":{"text":"🌍"}} {"done":true}`)), emit)
	})
	a.ServeHTTP(w, httptest.NewRequest("POST", "http://localhost/v1/chat/completions", strings.NewReader(chatStream)))
	events := strings.Split(w.Body.String(), "\n\n")
	if !strings.HasPrefix(w.Header().Get("Content-Type"), "text/event-stream") || len(events) != 5 || events[3] != "data: [DONE]" || events[4] != "" {
		t.Fatal(w.Body)
	}
	var id string
	for i, data := range events[:3] {
		var event struct {
			ID, Object, Model string
			Choices           []struct {
				Delta  message
				Finish *string `json:"finish_reason"`
			}
		}
		if json.Unmarshal([]byte(strings.TrimPrefix(data, "data: ")), &event) != nil || len(event.Choices) != 1 || event.Object != "chat.completion.chunk" || event.Model != "apple-foundation" {
			t.Fatal(data)
		}
		if i == 0 {
			id = event.ID
		}
		choice := event.Choices[0]
		want := []message{{"assistant", "Hi\n"}, {"", "🌍"}, {}}[i]
		if id == "" || event.ID != id || choice.Delta != want || (i < 2 && choice.Finish != nil) || (i == 2 && (choice.Finish == nil || *choice.Finish != "stop")) {
			t.Fatal(data)
		}
	}
	normal := post(a, "chat/completions", strings.Replace(chatStream, "true", "false", 1))
	if !strings.Contains(normal.Body.String(), `"content":"ok"`) || a.pool.slots["apple-foundation"].loads != 1 {
		t.Fatal("worker not reused after stream")
	}
}

func TestStreamSpeechFormats(t *testing.T) {
	a := streamAPI(t, func(ctx context.Context, q request, emit emitChunk) (reply, error) {
		if !q.Stream || q.Voice != "af_heart" {
			t.Fatal(q)
		}
		return readReply(ctx, json.NewDecoder(strings.NewReader(`{"chunk":{"bytes":"AQI="}} {"chunk":{"bytes":"AwQ="}} {"done":true}`)), emit)
	})
	raw := post(a, "audio/speech", `{"model":"tts-1","input":"hi","stream":true}`)
	if !raw.Flushed || raw.Header().Get("Content-Type") != "application/octet-stream" || !bytes.Equal(raw.Body.Bytes(), []byte{1, 2, 3, 4}) {
		t.Fatal(raw.Body)
	}
	sse := post(a, "audio/speech", `{"model":"kokoro","input":"hi","stream_format":"sse","response_format":"pcm"}`)
	if !sse.Flushed || strings.Count(sse.Body.String(), "speech.audio.delta") != 2 || !strings.Contains(sse.Body.String(), "AQI=") || !strings.HasSuffix(sse.Body.String(), "data: {\"type\":\"speech.audio.done\"}\n\n") {
		t.Fatal(sse.Body)
	}
}

func TestStreamTranscription(t *testing.T) {
	var path string
	a := streamAPI(t, func(ctx context.Context, q request, emit emitChunk) (reply, error) {
		path = q.File
		if !q.Stream || q.Language != "en" {
			t.Fatal(q)
		}
		return readReply(ctx, json.NewDecoder(strings.NewReader(`{"chunk":{"text":" hello "}} {"chunk":{"text":"there "}} {"done":true,"text":"hello there"}`)), emit)
	})
	for _, stream := range []string{"bad", "true"} {
		var body bytes.Buffer
		form := multipart.NewWriter(&body)
		form.WriteField("model", "whisper-1")
		form.WriteField("language", "en")
		form.WriteField("stream", stream)
		file, _ := form.CreateFormFile("file", "example.wav")
		file.Write([]byte("audio"))
		form.Close()
		r := httptest.NewRequest("POST", "http://localhost/v1/audio/transcriptions", &body)
		r.Header.Set("Content-Type", form.FormDataContentType())
		w := httptest.NewRecorder()
		a.ServeHTTP(w, r)
		if stream == "bad" {
			if w.Code != 400 || path != "" {
				t.Fatal(w.Body)
			}
			continue
		}
		if !w.Flushed || path == "" || !strings.Contains(w.Body.String(), `"delta":"hello"`) || !strings.Contains(w.Body.String(), `"delta":" there"`) || !strings.Contains(w.Body.String(), `"text":"hello there","type":"transcript.text.done"`) {
			t.Fatal(w.Body)
		}
		if _, err := os.Stat(path); !os.IsNotExist(err) {
			t.Fatal("temporary file left behind")
		}
	}
}

func TestStreamFailures(t *testing.T) {
	frames := `{"error":"bad input","status":422}`
	a := streamAPI(t, func(ctx context.Context, _ request, emit emitChunk) (reply, error) {
		return readReply(ctx, json.NewDecoder(strings.NewReader(frames)), emit)
	})
	early := post(a, "chat/completions", chatStream)
	if early.Code != 422 || !json.Valid(early.Body.Bytes()) || early.Flushed {
		t.Fatal(early.Body)
	}
	frames = `{"chunk":{"text":"start"}}` + frames
	late := post(a, "chat/completions", chatStream)
	if late.Code != 200 || !strings.Contains(late.Body.String(), `data: {"error":`) || strings.Contains(late.Body.String(), "[DONE]") {
		t.Fatal(late.Body)
	}
	frames = `{"chunk":{"text":"partial"}}`
	broken := post(a, "chat/completions", chatStream)
	slot := a.pool.slots["apple-foundation"]
	if !strings.Contains(broken.Body.String(), `"code":502`) || slot.engine != nil || slot.loads != 1 {
		t.Fatal("incomplete stream should discard worker", broken.Body)
	}
	frames = `{"chunk":{"bytes":"AQI="}}`
	defer func() {
		if recover() != http.ErrAbortHandler || a.pool.slots["kokoro"].engine != nil {
			t.Fatal("truncated PCM should abort HTTP and discard worker")
		}
	}()
	post(a, "audio/speech", `{"model":"kokoro","input":"hi","stream":true}`)
}

func TestStreamConsumerStops(t *testing.T) {
	for _, cancel := range []bool{false, true} {
		ctx, stop := context.WithCancel(context.Background())
		decoder := json.NewDecoder(strings.NewReader(`{"chunk":{"text":"first"}} {"chunk":{"text":"second"}} {"done":true}`))
		count := 0
		_, err := readReply(ctx, decoder, func(c chunk) error {
			count++
			if cancel {
				stop()
				return nil
			}
			return io.ErrClosedPipe
		})
		stop()
		want := io.ErrClosedPipe
		if cancel {
			want = context.Canceled
		}
		if count != 1 || !errors.Is(err, want) {
			t.Fatalf("count %d, err %v", count, err)
		}
	}
}

func TestStreamRequiresTerminalFrame(t *testing.T) {
	for _, frames := range []string{
		`{"text":"buffered"}`,
		`{"chunk":{"text":"hello"},"done":true}`,
		`{"chunk":{"text":"hello"}} {"ready":true}`,
		`{"chunk":{"text":"hello"}} {"done":`,
	} {
		decoder := json.NewDecoder(strings.NewReader(frames))
		if _, err := readReply(context.Background(), decoder, func(chunk) error { return nil }); err == nil {
			t.Errorf("accepted invalid stream %s", frames)
		}
	}
}
