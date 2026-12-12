package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"
)

func testAPI(t *testing.T, infer func(request) (reply, error)) *api {
	t.Helper()
	p := newPool(3, func(context.Context, string) (worker, error) { return &fakeWorker{infer: infer}, nil })
	t.Cleanup(p.stop)
	return &api{pool: p, timeout: time.Second, requests: make(chan struct{}, 1)}
}

func post(a *api, path, body string) *httptest.ResponseRecorder {
	w := httptest.NewRecorder()
	a.ServeHTTP(w, httptest.NewRequest(http.MethodPost, "http://127.0.0.1:11435/v1/"+path, strings.NewReader(body)))
	return w
}

func TestRejectionsAreCold(t *testing.T) {
	a := testAPI(t, nil)
	for _, tc := range []struct {
		path, body string
		code       int
	}{
		{"chat/completions", `{"model":"apple-foundation","messages":[]}`, 400},
		{"chat/completions", `{"model":"apple-foundation","messages":[{"role":"user","content":"test"}],"stream":true,"n":2}`, 400},
		{"audio/speech", `{"model":"kokoro","input":"ok","stream":true,"response_format":"wav"}`, 400},
		{"audio/speech", `{"model":"kokoro","input":"ok","stream_format":"unknown"}`, 400},
		{"audio/speech", `{"model":"kokoro","input":"ok","speed":0}`, 400},
		{"audio/speech", `{"model":"unknown","input":"ok"}`, 404},
		{"audio/speech", strings.Repeat("x", 129<<10), 413},
		{"audio/transcriptions", "", 400},
	} {
		w := post(a, tc.path, tc.body)
		if w.Code != tc.code || !json.Valid(w.Body.Bytes()) {
			t.Errorf("%s: %d %s", tc.path, w.Code, w.Body)
		}
	}
	a.key = "secret"
	for _, tc := range []struct {
		host, origin, token string
		code                int
	}{
		{"localhost", "", "", 401}, {"localhost", "", "Bearer secret", 200},
		{"other.test", "", "Bearer secret", 403}, {"localhost", "https://example.org", "Bearer secret", 403},
	} {
		r := httptest.NewRequest("GET", "http://"+tc.host+"/v1/models", nil)
		r.Header.Set("Origin", tc.origin)
		r.Header.Set("Authorization", tc.token)
		w := httptest.NewRecorder()
		a.ServeHTTP(w, r)
		if w.Code != tc.code {
			t.Errorf("status = %d", w.Code)
		}
	}
	if len(a.pool.slots) != 0 {
		t.Fatal("unexpected load")
	}
}

func TestSpeechAndChat(t *testing.T) {
	a := testAPI(t, func(q request) (reply, error) {
		if q.Input != "" {
			if q.Voice != "af_heart" {
				t.Error(q.Voice)
			}
			return reply{Audio: []byte{1, 2, 3, 4}}, nil
		}
		if len(q.Messages) != 1 || q.MaxTokens == nil || *q.MaxTokens != 10 {
			t.Error("wrong prompt")
		}
		return reply{Text: "Paris"}, nil
	})
	w := post(a, "audio/speech", `{"model":"tts-1","input":"hi","voice":"alloy"}`)
	b := w.Body.Bytes()
	if w.Code != 200 || len(b) != 48 || string(b[0:4]) != "RIFF" || binary.LittleEndian.Uint32(b[24:]) != 24000 || binary.LittleEndian.Uint32(b[40:]) != 4 {
		t.Fatal("invalid WAV")
	}
	w = post(a, "audio/speech", `{"model":"kokoro","input":"hi","response_format":"pcm"}`)
	if w.Body.Len() != 4 || a.pool.slots["kokoro"].loads != 1 {
		t.Fatal("alias did not share worker")
	}
	w = post(a, "chat/completions", `{"model":"apple-foundation","messages":[{"role":"user","content":"capital?"}],"max_tokens":10}`)
	if w.Code != 200 || !strings.Contains(w.Body.String(), `"content":"Paris"`) {
		t.Fatal(w.Body)
	}
}

func TestTranscriptionRemovesTempFile(t *testing.T) {
	var path string
	a := testAPI(t, func(q request) (reply, error) {
		path = q.File
		data, err := os.ReadFile(path)
		if err != nil || string(data) != "audio" || q.Language != "en" {
			t.Fatal("bad upload")
		}
		return reply{Text: "hello"}, nil
	})
	var body bytes.Buffer
	form := multipart.NewWriter(&body)
	form.WriteField("model", "whisper-1")
	form.WriteField("language", "en")
	file, _ := form.CreateFormFile("file", "example.wav")
	file.Write([]byte("audio"))
	form.Close()
	r := httptest.NewRequest("POST", "http://localhost/v1/audio/transcriptions", &body)
	r.Header.Set("Content-Type", form.FormDataContentType())
	w := httptest.NewRecorder()
	a.ServeHTTP(w, r)
	if w.Code != 200 || strings.TrimSpace(w.Body.String()) != `{"text":"hello"}` {
		t.Fatal(w.Body)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatal("temporary file left behind")
	}
}

func TestDetailedTranscription(t *testing.T) {
	start, middle, end, probability := 2.0, 2.5, 3.0, 0.9
	a := testAPI(t, func(q request) (reply, error) {
		if !q.Detailed || q.Stream {
			t.Fatal("expected buffered alignment request")
		}
		return reply{Transcription: &alignedTranscription{
			Text: "Apple, apple. Banana.", Duration: 4,
			Segments: []timedSegment{
				{Text: "Apple, apple.", Start: &start, End: &end, Words: []timedWord{
					{Text: "Apple,", Start: &start, End: &middle, Probability: &probability},
					{Text: "apple.", Start: &middle, End: &end},
				}},
				{Text: "Banana."},
			},
		}}, nil
	})
	send := func(stream string) *httptest.ResponseRecorder {
		var body bytes.Buffer
		form := multipart.NewWriter(&body)
		form.WriteField("model", "whisper-1")
		form.WriteField("response_format", "verbose_json")
		form.WriteField("stream", stream)
		file, _ := form.CreateFormFile("file", "example.wav")
		file.Write([]byte("audio"))
		form.Close()
		r := httptest.NewRequest("POST", "http://localhost/v1/audio/transcriptions", &body)
		r.Header.Set("Content-Type", form.FormDataContentType())
		w := httptest.NewRecorder()
		a.ServeHTTP(w, r)
		return w
	}
	if w := send("true"); w.Code != 400 || len(a.pool.slots) != 0 {
		t.Fatalf("detailed streaming must be rejected before loading a worker: %d %s", w.Code, w.Body)
	}
	w := send("false")
	var result struct {
		alignedTranscription
		Words []timedWord `json:"words"`
	}
	if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &result) != nil || result.Duration != 4 ||
		len(result.Segments) != 2 || len(result.Words) != 2 || result.Words[0].Text != "Apple," ||
		result.Words[1].Text != "apple." || !strings.Contains(w.Body.String(), `"start":null,"end":null,"words":null`) ||
		result.Words[0].Probability == nil || *result.Words[0].Probability != probability {
		t.Fatalf("unexpected alignment: %d %s", w.Code, w.Body)
	}
}

func TestDetailedSpeech(t *testing.T) {
	start, end := 0.0, 0.5
	a := testAPI(t, func(q request) (reply, error) {
		if !q.Detailed || q.Stream {
			t.Fatal("expected buffered alignment request")
		}
		return reply{Audio: make([]byte, 48000), SpeechWords: []timedWord{
			{Text: "Well", Start: &start, End: &end}, {Text: "well"},
		}}, nil
	})
	w := post(a, "audio/speech", `{"model":"kokoro","input":"Well, well","response_format":"verbose_json","stream_format":"sse"}`)
	if w.Code != 400 || len(a.pool.slots) != 0 {
		t.Fatalf("detailed streaming must be rejected before loading a worker: %d %s", w.Code, w.Body)
	}
	w = post(a, "audio/speech", `{"model":"kokoro","input":"Well, well","response_format":"verbose_json"}`)
	var result struct {
		Audio    []byte
		Duration float64
		Words    []timedWord
	}
	if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &result) != nil || result.Duration != 1 ||
		len(result.Words) != 2 || result.Words[0].Start == nil || *result.Words[0].Start != 0 || result.Words[1].Start != nil ||
		len(result.Audio) != 48044 || string(result.Audio[:4]) != "RIFF" || binary.LittleEndian.Uint32(result.Audio[24:]) != 24000 {
		t.Fatal("invalid detailed speech result")
	}
}

func TestPhonemeEvidence(t *testing.T) {
	var path string
	a := testAPI(t, func(q request) (reply, error) {
		path = q.File
		if audio, err := os.ReadFile(path); err != nil || string(audio) != "clip" || q.Stream {
			t.Fatal("bad HuPER upload")
		}
		return reply{Evidence: &phonemeEvidence{
			Rows: [][]float32{{-2.5, -0.1}}, Tokens: map[string]int{"SH": 1}, BlankTokens: []int{0},
		}}, nil
	})
	send := func(model, stream, filename string) *httptest.ResponseRecorder {
		var body bytes.Buffer
		form := multipart.NewWriter(&body)
		form.WriteField("model", model)
		form.WriteField("stream", stream)
		file, _ := form.CreateFormFile("file", filename)
		file.Write([]byte("clip"))
		form.Close()
		r := httptest.NewRequest(http.MethodPost, "http://localhost/v1/audio/phonemes", &body)
		r.Header.Set("Content-Type", form.FormDataContentType())
		w := httptest.NewRecorder()
		a.ServeHTTP(w, r)
		return w
	}
	if w := send("whisper-1", "", "clip.wav"); w.Code != 404 {
		t.Fatalf("wrong model: %d %s", w.Code, w.Body)
	}
	if w := send("huper", "true", "clip.wav"); w.Code != 400 {
		t.Fatalf("unsupported stream: %d %s", w.Code, w.Body)
	}
	if w := send("huper", "", "clip.txt"); w.Code != 400 {
		t.Fatalf("bad extension: %d %s", w.Code, w.Body)
	}
	if len(a.pool.slots) != 0 {
		t.Fatal("invalid requests loaded a worker")
	}
	for range 2 {
		w := send("huper", "", "clip.wav")
		if w.Code != 200 || strings.TrimSpace(w.Body.String()) != `{"rows":[[-2.5,-0.1]],"tokens":{"SH":1},"blank_tokens":[0]}` {
			t.Fatalf("bad evidence: %d %s", w.Code, w.Body)
		}
		if _, err := os.Stat(path); !os.IsNotExist(err) {
			t.Fatal("temporary file left behind")
		}
	}
	if a.pool.slots["huper"].loads != 1 {
		t.Fatal("HuPER worker was not reused")
	}
}
