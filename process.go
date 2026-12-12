package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/exec"
)

type message struct {
	Role    string `json:"role"`
	Content string `json:"content"`
}

type request struct {
	Stream      bool      `json:"stream,omitempty"`
	Detailed    bool      `json:"detailed,omitempty"`
	Input       string    `json:"input,omitempty"`
	Voice       string    `json:"voice,omitempty"`
	Speed       *float64  `json:"speed,omitempty"`
	File        string    `json:"file,omitempty"`
	Language    string    `json:"language,omitempty"`
	Messages    []message `json:"messages,omitempty"`
	Temperature *float64  `json:"temperature,omitempty"`
	MaxTokens   *int      `json:"max_tokens,omitempty"`
}

// A streaming call emits zero or more chunks, then one done or error
// reply. The synchronous callback applies backpressure to the pipe.
type chunk struct {
	Text  string
	Bytes []byte
}

type emitChunk func(chunk) error

type phonemeEvidence struct {
	Rows        [][]float32    `json:"rows"`
	Tokens      map[string]int `json:"tokens"`
	BlankTokens []int          `json:"blank_tokens"`
}

type timedWord struct {
	Text        string   `json:"text"`
	Start       *float64 `json:"start"`
	End         *float64 `json:"end"`
	Probability *float64 `json:"probability,omitempty"`
}

type timedSegment struct {
	Text  string      `json:"text"`
	Start *float64    `json:"start"`
	End   *float64    `json:"end"`
	Words []timedWord `json:"words"`
}

type alignedTranscription struct {
	Text     string         `json:"text"`
	Duration float64        `json:"duration"`
	Segments []timedSegment `json:"segments"`
}

type reply struct {
	Ready         bool
	Chunk         *chunk
	Done          bool
	Text          string
	Audio         []byte
	Evidence      *phonemeEvidence
	Transcription *alignedTranscription
	SpeechWords   []timedWord
	Error         string
	Status        int
}

type process struct {
	cmd     *exec.Cmd
	input   io.WriteCloser
	output  *os.File
	decoder *json.Decoder
}

func startWorker(binary string, assets map[string]string) factory {
	return func(ctx context.Context, id string) (worker, error) {
		cmd := exec.Command(binary, id, assets[id])
		// Only pass runtime settings. API keys and app environment stay out.
		cmd.Env = []string{"HOME=" + os.Getenv("HOME"), "TMPDIR=" + os.TempDir(), "PATH=/usr/bin:/bin"}
		reader, writer, err := os.Pipe()
		if err != nil {
			return nil, err
		}
		cmd.ExtraFiles = []*os.File{writer}
		input, err := cmd.StdinPipe()
		if err != nil {
			writer.Close()
			reader.Close()
			return nil, err
		}
		if err = cmd.Start(); err != nil {
			writer.Close()
			input.Close()
			reader.Close()
			return nil, err
		}
		writer.Close()
		w := &process{cmd, input, reader, json.NewDecoder(reader)}
		ready, err := w.exchange(ctx, nil, nil)
		if err != nil || !ready.Ready {
			w.close()
			if err != nil {
				return nil, err
			}
			return nil, problem(503, ready.Error)
		}
		return w, nil
	}
}

func (w *process) exchange(ctx context.Context, req *request, emit emitChunk) (result reply, err error) {
	cancel := context.AfterFunc(ctx, func() { w.cmd.Process.Kill() })
	defer func() {
		// Disarm the kill callback before allowing worker reuse.
		if !cancel() || ctx.Err() != nil {
			result, err = reply{}, ctx.Err()
		}
	}()

	if req != nil {
		if err := json.NewEncoder(w.input).Encode(req); err != nil {
			return reply{}, err
		}
	}
	return readReply(ctx, w.decoder, emit)
}

func readReply(ctx context.Context, decoder *json.Decoder, emit emitChunk) (reply, error) {
	for {
		var out reply
		if err := decoder.Decode(&out); err != nil {
			return reply{}, err
		}
		if err := ctx.Err(); err != nil {
			return reply{}, err
		}
		if out.Chunk == nil {
			if out.Error == "" && out.Done != (emit != nil) {
				return reply{}, errors.New("unexpected worker completion")
			}
			return out, nil
		}
		if emit == nil || out.Done || out.Error != "" || out.Ready {
			return reply{}, errors.New("unexpected worker chunk")
		}
		if err := emit(*out.Chunk); err != nil {
			return reply{}, err
		}
	}
}

func (w *process) call(ctx context.Context, req request, emit emitChunk) (reply, error) {
	return w.exchange(ctx, &req, emit)
}

func (w *process) close() {
	w.input.Close()
	w.output.Close()
	w.cmd.Process.Kill()
	w.cmd.Wait()
}
