package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"time"
	"unicode"
)

// Delay committing HTTP 200 until the first output. Model loading and
// validation failures can still use the ordinary HTTP error envelope.
type streamWriter struct {
	w       http.ResponseWriter
	raw     bool
	started bool
	broken  bool
}

func newStreamWriter(ctx context.Context, w http.ResponseWriter) *streamWriter {
	// A stalled reader can block Flush even after the worker has been
	// killed. Bound writes too, allowing time for a final timeout event.
	if deadline, ok := ctx.Deadline(); ok {
		http.NewResponseController(w).SetWriteDeadline(deadline.Add(time.Second))
	}
	return &streamWriter{w: w}
}

func (s *streamWriter) write(data []byte) error {
	if !s.started {
		s.started = true
		if s.raw {
			s.w.Header().Set("Content-Type", "application/octet-stream")
		} else {
			s.w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
		}
	}
	if _, err := s.w.Write(data); err != nil {
		s.broken = true
		return err
	}
	err := http.NewResponseController(s.w).Flush()
	s.broken = err != nil
	return err
}

func (s *streamWriter) event(v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return s.write(append(append([]byte("data: "), data...), '\n', '\n'))
}

func (s *streamWriter) finish(err error) error {
	if err == nil || !s.started {
		return err
	}
	// Never append JSON to PCM or a partially written event. Abort the
	// chunked response so clients can distinguish truncation from EOF.
	if s.raw || s.broken {
		panic(http.ErrAbortHandler)
	}
	_, body := errorResponse(err)
	if s.event(body) != nil {
		panic(http.ErrAbortHandler)
	}
	return nil
}

func (a *api) streamChat(ctx context.Context, w http.ResponseWriter, req request, id string) error {
	s := newStreamWriter(ctx, w)
	created := time.Now().Unix()
	event := func(delta map[string]string, reason any) any {
		return map[string]any{
			"id": id, "created": created, "model": "apple-foundation", "object": "chat.completion.chunk",
			"choices": []any{map[string]any{"index": 0, "delta": delta, "finish_reason": reason}},
		}
	}
	_, err := a.pool.execute(ctx, "apple-foundation", req, func(c chunk) error {
		if c.Text == "" || c.Bytes != nil {
			return errors.New("expected chat text")
		}
		delta := map[string]string{"content": c.Text}
		if !s.started {
			delta["role"] = "assistant"
		}
		return s.event(event(delta, nil))
	})
	if err == nil && !s.started {
		err = s.event(event(map[string]string{"role": "assistant"}, nil))
	}
	if err == nil {
		err = s.event(event(map[string]string{}, "stop"))
	}
	if err == nil {
		err = s.write([]byte("data: [DONE]\n\n"))
	}
	return s.finish(err)
}

func (a *api) streamSpeech(ctx context.Context, w http.ResponseWriter, req request, sse bool) error {
	s := newStreamWriter(ctx, w)
	s.raw = !sse
	_, err := a.pool.execute(ctx, "kokoro", req, func(c chunk) error {
		if len(c.Bytes) == 0 || len(c.Bytes)%2 != 0 || c.Text != "" {
			return errors.New("expected complete PCM samples")
		}
		if s.raw {
			return s.write(c.Bytes)
		}
		return s.event(map[string]any{"type": "speech.audio.delta", "audio": c.Bytes})
	})
	if err == nil && !s.started {
		err = errors.New("empty audio stream")
	}
	if err == nil && sse {
		err = s.event(map[string]string{"type": "speech.audio.done"})
	}
	return s.finish(err)
}

func (a *api) streamTranscription(ctx context.Context, w http.ResponseWriter, req request) error {
	s := newStreamWriter(ctx, w)
	// Trim only the outside of the transcript, preserving spaces between
	// windows even when a window ends with whitespace.
	var pending string
	out, err := a.pool.execute(ctx, "whisper-1", req, func(c chunk) error {
		if c.Text == "" || c.Bytes != nil {
			return errors.New("expected transcript text")
		}
		text := pending + c.Text
		if !s.started {
			text = strings.TrimLeftFunc(text, unicode.IsSpace)
		}
		delta := strings.TrimRightFunc(text, unicode.IsSpace)
		pending = text[len(delta):]
		if delta == "" {
			return nil
		}
		return s.event(map[string]string{"type": "transcript.text.delta", "delta": delta})
	})
	if err == nil {
		err = s.event(map[string]string{"type": "transcript.text.done", "text": out.Text})
	}
	return s.finish(err)
}
