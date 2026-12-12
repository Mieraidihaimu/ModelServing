package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
	"unicode/utf8"
)

type api struct {
	pool     *pool
	key      string
	timeout  time.Duration
	requests chan struct{}
}

type apiError struct {
	status int
	msg    string
}

func (e *apiError) Error() string          { return e.msg }
func problem(status int, msg string) error { return &apiError{status, msg} }

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(v)
}

func errorResponse(err error) (int, any) {
	var e *apiError
	if !errors.As(err, &e) {
		e = &apiError{502, "Model worker failed. Check the installation and local model files."}
		if errors.Is(err, context.DeadlineExceeded) {
			e = &apiError{504, "Inference timed out."}
		}
	}
	kind := "invalid_request_error"
	if e.status >= 500 {
		kind = "server_error"
	}
	if e.status == 401 {
		kind = "authentication_error"
	}
	return e.status, map[string]any{"error": map[string]any{"message": e.msg, "type": kind, "code": e.status}}
}

func (a *api) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if err := a.route(w, r); err != nil {
		status, body := errorResponse(err)
		writeJSON(w, status, body)
	}
}

func (a *api) route(w http.ResponseWriter, r *http.Request) error {
	host, _, err := net.SplitHostPort(r.Host)
	if err != nil {
		host = r.Host
	}
	if (host != "127.0.0.1" && host != "localhost") || r.Header.Get("Origin") != "" || r.Header.Get("Sec-Fetch-Site") == "cross-site" {
		return problem(403, "Use a local native client.")
	}
	if a.key != "" && subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), []byte("Bearer "+a.key)) != 1 {
		return problem(401, "A valid bearer token is required.")
	}
	switch r.URL.Path {
	case "/health", "/v1/models":
		if r.Method != http.MethodGet {
			return problem(405, "Use GET.")
		}
		if r.URL.Path == "/health" {
			writeJSON(w, 200, a.pool.status())
		} else {
			list := []any{}
			for _, id := range ids {
				list = append(list, map[string]any{"id": id, "object": "model", "owned_by": "local", "created": 0})
			}
			writeJSON(w, 200, map[string]any{"object": "list", "data": list})
		}
		return nil
	case "/v1/chat/completions", "/v1/audio/speech", "/v1/audio/transcriptions", "/v1/audio/phonemes":
		if r.Method != http.MethodPost {
			return problem(405, "Use POST.")
		}
	default:
		return problem(404, "Unknown endpoint.")
	}
	select {
	case a.requests <- struct{}{}:
		defer func() { <-a.requests }()
	default:
		return problem(429, "Too many requests.")
	}
	ctx, cancel := context.WithTimeout(r.Context(), a.timeout)
	defer cancel()
	if r.URL.Path == "/v1/audio/transcriptions" || r.URL.Path == "/v1/audio/phonemes" {
		return a.recognizeAudio(ctx, w, r)
	}
	r.Body = http.MaxBytesReader(w, r.Body, 128<<10)
	data, err := io.ReadAll(r.Body)
	if err != nil {
		return problem(413, "Request exceeds 128 KiB.")
	}
	if r.URL.Path == "/v1/audio/speech" {
		return a.speech(ctx, w, data)
	}
	return a.chat(ctx, w, data)
}

func (a *api) chat(ctx context.Context, w http.ResponseWriter, data []byte) error {
	var q struct {
		Model         string
		Messages      []message
		Stream        bool
		Temperature   *float64
		MaxTokens     *int `json:"max_tokens"`
		MaxCompletion *int `json:"max_completion_tokens"`
		Tools         []json.RawMessage
		N             *int
	}
	if json.Unmarshal(data, &q) != nil || len(q.Messages) == 0 || q.Messages[len(q.Messages)-1].Role != "user" {
		return problem(400, "Expected text messages ending with a user prompt.")
	}
	if q.Model != "apple-foundation" {
		return problem(404, "Expected model apple-foundation.")
	}
	if len(q.Tools) > 0 || (q.N != nil && *q.N != 1) {
		return problem(400, "Only single text completions are supported.")
	}
	if q.MaxCompletion != nil {
		q.MaxTokens = q.MaxCompletion
	}
	if q.MaxTokens != nil && (*q.MaxTokens < 1 || *q.MaxTokens > 4096) || q.Temperature != nil && (*q.Temperature < 0 || *q.Temperature > 2) {
		return problem(400, "Expected 1-4096 response tokens and temperature in [0, 2].")
	}
	for i, m := range q.Messages {
		if strings.TrimSpace(m.Content) == "" || !(m.Role == "user" || m.Role == "assistant" || i == 0 && (m.Role == "system" || m.Role == "developer")) {
			return problem(400, "Use nonempty user/assistant text and at most one leading system or developer message.")
		}
	}
	req := request{Messages: q.Messages, MaxTokens: q.MaxTokens, Temperature: q.Temperature}
	var id [12]byte
	rand.Read(id[:])
	completionID := fmt.Sprintf("chatcmpl-%x", id)
	if q.Stream {
		return a.streamChat(ctx, w, req, completionID)
	}
	out, err := a.pool.run(ctx, q.Model, req)
	if err != nil {
		return err
	}
	writeJSON(w, 200, map[string]any{
		"object": "chat.completion", "model": q.Model, "id": completionID, "created": time.Now().Unix(),
		"choices": []any{map[string]any{"index": 0, "message": message{"assistant", out.Text}, "finish_reason": "stop"}},
	})
	return nil
}

func (a *api) speech(ctx context.Context, w http.ResponseWriter, data []byte) error {
	var q struct {
		Model, Voice, Input string
		Speed               *float64
		Stream              bool
		StreamFormat        string `json:"stream_format"`
		Format              string `json:"response_format"`
	}
	if json.Unmarshal(data, &q) != nil || strings.TrimSpace(q.Input) == "" || utf8.RuneCountInString(q.Input) > 4096 {
		return problem(400, "Expected 1-4096 characters of input.")
	}
	if q.Model != "kokoro" && q.Model != "tts-1" {
		return problem(404, "Expected model kokoro or tts-1.")
	}
	if q.Voice == "" || q.Voice == "alloy" {
		q.Voice = "af_heart"
	}
	if q.Speed != nil && (*q.Speed < 0.5 || *q.Speed > 2) {
		return problem(400, "Expected speed in [0.5, 2].")
	}
	if q.Format != "" && q.Format != "wav" && q.Format != "pcm" && q.Format != "verbose_json" {
		return problem(400, "Choose wav, pcm or verbose_json.")
	}
	req := request{Input: strings.TrimSpace(q.Input), Voice: q.Voice, Speed: q.Speed, Detailed: q.Format == "verbose_json"}
	if q.Stream || q.StreamFormat != "" {
		if q.Format == "wav" || req.Detailed || (q.StreamFormat != "" && q.StreamFormat != "audio" && q.StreamFormat != "sse") {
			return problem(400, "Streaming requires pcm and stream_format audio or sse.")
		}
		return a.streamSpeech(ctx, w, req, q.StreamFormat == "sse")
	}
	out, err := a.pool.run(ctx, "kokoro", req)
	if err != nil {
		return err
	}
	if req.Detailed {
		if out.SpeechWords == nil || len(out.Audio) == 0 || len(out.Audio)%2 != 0 {
			return problem(502, "Kokoro returned no detailed speech result.")
		}
		var wav bytes.Buffer
		wav.Grow(44 + len(out.Audio))
		writeWAVHeader(&wav, uint32(len(out.Audio)))
		wav.Write(out.Audio)
		writeJSON(w, 200, struct {
			Audio    []byte      `json:"audio"`
			Duration float64     `json:"duration"`
			Words    []timedWord `json:"words"`
		}{wav.Bytes(), float64(len(out.Audio)/2) / 24000, out.SpeechWords})
		return nil
	}
	if q.Format == "pcm" {
		w.Header().Set("Content-Type", "application/octet-stream")
	} else {
		w.Header().Set("Content-Type", "audio/wav")
		writeWAVHeader(w, uint32(len(out.Audio)))
	}
	w.Write(out.Audio)
	return nil
}

func writeWAVHeader(w io.Writer, size uint32) {
	// RIFF PCM, signed little-endian mono at 24 kHz.
	binary.Write(w, binary.LittleEndian, struct {
		RIFF                 [4]byte
		Size                 uint32
		Format               [8]byte
		Length               uint32
		Codec, Channels      uint16
		Rate, BytesPerSecond uint32
		Align, Bits          uint16
		Data                 [4]byte
		Bytes                uint32
	}{[4]byte([]byte("RIFF")), 36 + size, [8]byte([]byte("WAVEfmt ")), 16, 1, 1, 24000, 48000, 2, 16, [4]byte([]byte("data")), size})
}

func (a *api) recognizeAudio(ctx context.Context, w http.ResponseWriter, r *http.Request) error {
	r.Body = http.MaxBytesReader(w, r.Body, 26<<20)
	media, _, _ := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if media != "multipart/form-data" {
		return problem(400, "Expected multipart/form-data.")
	}
	if err := r.ParseMultipartForm(1 << 20); err != nil {
		var limit *http.MaxBytesError
		if errors.As(err, &limit) {
			return problem(413, "Upload too large.")
		}
		return problem(400, "Malformed multipart request.")
	}
	defer r.MultipartForm.RemoveAll()
	model := "whisper-1"
	phonemes := r.URL.Path == "/v1/audio/phonemes"
	if phonemes {
		model = "huper"
	}
	if r.PostForm.Get("model") != model {
		return problem(404, "Expected model "+model+".")
	}
	format := r.PostForm.Get("response_format")
	stream := r.PostForm.Get("stream")
	if stream != "" && stream != "false" && stream != "true" || stream == "true" && (format == "text" || format == "verbose_json") {
		return problem(400, "Use stream=true or false. Streaming requires response_format=json or the default.")
	}
	if format != "" && format != "json" && format != "text" && format != "verbose_json" {
		return problem(400, "Choose json, text or verbose_json.")
	}
	if phonemes && (stream == "true" || format == "text" || format == "verbose_json") {
		return problem(400, "HuPER returns a single JSON response.")
	}
	files := r.MultipartForm.File["file"]
	if len(files) != 1 || files[0].Size == 0 {
		return problem(400, "Expected one nonempty audio file.")
	}
	if files[0].Size > 25<<20 {
		return problem(413, "Audio exceeds 25 MiB.")
	}
	ext := strings.ToLower(filepath.Ext(files[0].Filename))
	if !slices.Contains([]string{".wav", ".mp3", ".mp4", ".m4a", ".aac", ".flac", ".aiff", ".caf"}, ext) {
		return problem(400, "Unsupported audio file extension.")
	}
	src, err := files[0].Open()
	if err != nil {
		return err
	}
	defer src.Close()
	file, err := os.CreateTemp("", "modelserving-*"+ext)
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	_, err = io.Copy(file, src)
	closeErr := file.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	req := request{File: file.Name(), Language: r.PostForm.Get("language"), Detailed: format == "verbose_json"}
	if stream == "true" {
		return a.streamTranscription(ctx, w, req)
	}
	out, err := a.pool.run(ctx, model, req)
	if err != nil {
		return err
	}
	if phonemes {
		if out.Evidence == nil {
			return problem(502, "HuPER returned no phoneme evidence.")
		}
		writeJSON(w, 200, out.Evidence)
	} else if req.Detailed {
		if out.Transcription == nil || out.Transcription.Segments == nil {
			return problem(502, "Whisper returned no detailed transcription.")
		}
		words := []timedWord{}
		for _, segment := range out.Transcription.Segments {
			words = append(words, segment.Words...)
		}
		writeJSON(w, 200, struct {
			*alignedTranscription
			Words []timedWord `json:"words"`
		}{out.Transcription, words})
	} else if format == "text" {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		io.WriteString(w, out.Text)
	} else {
		writeJSON(w, 200, map[string]string{"text": out.Text})
	}
	return nil
}
