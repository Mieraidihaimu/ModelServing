package main

import (
	"context"
	"encoding/json"
	"io"
	"os"
	"os/exec"
)

type message struct {
	Role    string `json:"role"`
	Content string `json:"content"`
}

type request struct {
	Input       string    `json:"input,omitempty"`
	Voice       string    `json:"voice,omitempty"`
	Speed       *float64  `json:"speed,omitempty"`
	File        string    `json:"file,omitempty"`
	Language    string    `json:"language,omitempty"`
	Messages    []message `json:"messages,omitempty"`
	Temperature *float64  `json:"temperature,omitempty"`
	MaxTokens   *int      `json:"max_tokens,omitempty"`
}

type reply struct {
	Ready  bool
	Text   string
	Audio  []byte
	Error  string
	Status int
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
		ready, err := w.exchange(ctx, nil)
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

func (w *process) exchange(ctx context.Context, req *request) (reply, error) {
	cancel := context.AfterFunc(ctx, func() { w.cmd.Process.Kill() })

	if req != nil {
		if err := json.NewEncoder(w.input).Encode(req); err != nil {
			cancel()
			return reply{}, err
		}
	}
	var out reply
	err := w.decoder.Decode(&out)
	// Disarm the kill callback before returning a reusable worker to the pool.
	if !cancel() || ctx.Err() != nil {
		return reply{}, ctx.Err()
	}
	return out, err
}

func (w *process) call(ctx context.Context, req request) (reply, error) {
	return w.exchange(ctx, &req)
}

func (w *process) close() {
	w.input.Close()
	w.output.Close()
	w.cmd.Process.Kill()
	w.cmd.Wait()
}
