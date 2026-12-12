package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"
)

var ids = []string{"whisper-1", "kokoro", "apple-foundation", "huper"}

func resource(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

func kokoroDirectory(development string) string {
	if path := os.Getenv("KOKORO_DIR"); path != "" {
		return path
	}
	support, err := os.UserConfigDir()
	if err != nil {
		return development
	}
	installed := filepath.Join(support, "ModelServing", "kokoro")
	for _, path := range []string{installed, development} {
		weights, weightsErr := os.Stat(filepath.Join(path, "kokoro-v1_0.safetensors"))
		voices, voicesErr := os.Stat(filepath.Join(path, "voices.npz"))
		if weightsErr == nil && voicesErr == nil && weights.Mode().IsRegular() && voices.Mode().IsRegular() &&
			weights.Size() > 1024 && voices.Size() > 1024 {
			return path
		}
	}
	return installed
}

func main() {
	exe, err := os.Executable()
	if err != nil {
		log.Fatal(err)
	}
	dir := filepath.Dir(exe)
	// The distribution lives in ModelServing/.build/bin.
	siblings := filepath.Clean(filepath.Join(dir, "../../.."))
	port := flag.Int("port", 11435, "IPv4 loopback port")
	idle := flag.Duration("idle", 10*time.Minute, "time to retain an unused worker")
	limit := flag.Int("resident", 3, fmt.Sprintf("maximum simultaneous model workers (1-%d)", len(ids)))
	timeout := flag.Duration("timeout", 5*time.Minute, "maximum queue plus inference time")
	flag.Parse()
	if *port < 1 || *port > 65535 || *idle <= 0 || *limit < 1 || *limit > len(ids) || *timeout <= 0 {
		log.Fatal("invalid port, resident limit or duration")
	}
	binary := filepath.Join(dir, "InferenceWorker")
	if _, err := os.Stat(binary); err != nil {
		log.Fatal("Missing InferenceWorker. Run make build.")
	}
	assets := map[string]string{
		"kokoro":    kokoroDirectory(filepath.Join(siblings, "PageHum/Resources")),
		"whisper-1": resource("WHISPER_DIR", filepath.Join(siblings, "audio-capture/build/Audio Capture.app/Contents/Resources/WhisperKit/models")),
		"huper":     resource("HUPER_DIR", filepath.Join(siblings, "VocalCoach/Sources/Articulate/Models/HuPER")),
	}
	p := newPool(*limit, startWorker(binary, assets))
	if !monitor(p) {
		log.Fatal("cannot register macOS memory pressure source")
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	go func() {
		ticker := time.NewTicker(min(*idle, time.Minute))
		defer ticker.Stop()
		for {
			select {
			case now := <-ticker.C:
				p.expire(now.Add(-*idle))
			case <-ctx.Done():
				return
			}
		}
	}()
	api := &api{pool: p, key: os.Getenv("MODELSERVING_API_KEY"), timeout: *timeout, requests: make(chan struct{}, 16)}
	server := &http.Server{
		Addr: fmt.Sprintf("127.0.0.1:%d", *port), Handler: api,
		ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 60 * time.Second,
		IdleTimeout: 60 * time.Second, WriteTimeout: *timeout + 90*time.Second, MaxHeaderBytes: 16384,
	}
	done := make(chan struct{})
	go func() {
		<-ctx.Done()
		p.stop()
		shutdown, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		if server.Shutdown(shutdown) != nil {
			server.Close()
		}
		close(done)
	}()
	log.Printf("ModelServing listening at http://%s/v1", server.Addr)
	if err := server.ListenAndServe(); err != http.ErrServerClosed {
		log.Fatal(err)
	}
	<-done
}
