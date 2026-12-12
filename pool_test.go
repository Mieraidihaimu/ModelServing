package main

import (
	"context"
	"errors"
	"io"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

type fakeWorker struct {
	infer  func(request) (reply, error)
	closed atomic.Bool
}

func (w *fakeWorker) call(_ context.Context, req request, _ emitChunk) (reply, error) {
	if w.closed.Load() {
		return reply{}, io.EOF
	}
	if w.infer != nil {
		return w.infer(req)
	}
	return reply{Text: "ok"}, nil
}

func (w *fakeWorker) close() { w.closed.Store(true) }

func TestShareColdLoad(t *testing.T) {
	var starts, active atomic.Int32
	p := newPool(3, func(context.Context, string) (worker, error) {
		starts.Add(1)
		return &fakeWorker{infer: func(request) (reply, error) {
			if active.Add(1) != 1 {
				t.Error("concurrent use of one worker")
			}
			time.Sleep(time.Millisecond)
			active.Add(-1)
			return reply{}, nil
		}}, nil
	})
	defer p.stop()
	if starts.Load() != 0 {
		t.Fatal("eager load")
	}
	var group sync.WaitGroup
	for i := 0; i < 24; i++ {
		group.Add(1)
		go func() {
			defer group.Done()
			if _, err := p.run(context.Background(), "kokoro", request{}); err != nil {
				t.Error(err)
			}
		}()
	}
	group.Wait()
	if starts.Load() != 1 {
		t.Fatalf("loads = %d", starts.Load())
	}
}

func TestLRUAndPressure(t *testing.T) {
	engines := map[string]*fakeWorker{}
	p := newPool(2, func(_ context.Context, id string) (worker, error) {
		engines[id] = &fakeWorker{}
		return engines[id], nil
	})
	run := func(id string) {
		if _, err := p.run(context.Background(), id, request{}); err != nil {
			t.Fatal(err)
		}
	}
	run("a")
	run("b")
	run("a")
	run("c")
	if !engines["b"].closed.Load() || engines["a"].closed.Load() {
		t.Fatal("wrong LRU victim")
	}
	p.pressure(warning)
	if !engines["a"].closed.Load() || engines["c"].closed.Load() {
		t.Fatal("warning should retain most recent")
	}
	p.pressure(critical)
	if !engines["c"].closed.Load() {
		t.Fatal("critical did not evict")
	}
	if _, err := p.run(context.Background(), "c", request{}); err == nil {
		t.Fatal("loaded under critical pressure")
	}
	p.pressure(normal)
	run("a")
	p.expire(time.Now().Add(time.Second))
	if !engines["a"].closed.Load() {
		t.Fatal("idle worker retained")
	}
	run("a")
	p.stop()
	if !engines["a"].closed.Load() {
		t.Fatal("worker leaked on shutdown")
	}
}

func TestBusyWorkerAndCancelledWaiter(t *testing.T) {
	entered, release, finished := make(chan struct{}), make(chan struct{}), make(chan struct{})
	w := &fakeWorker{infer: func(request) (reply, error) {
		close(entered)
		<-release
		return reply{}, nil
	}}
	p := newPool(1, func(context.Context, string) (worker, error) { return w, nil })
	go func() { defer close(finished); p.run(context.Background(), "a", request{}) }()
	<-entered
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Millisecond)
	defer cancel()
	if _, err := p.run(ctx, "b", request{}); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatal(err)
	}
	p.expire(time.Now().Add(time.Hour))
	p.pressure(critical)
	p.pressure(normal) // the critical event must still retire the busy worker
	if w.closed.Load() {
		t.Fatal("busy worker was interrupted")
	}
	close(release)
	<-finished
	if !w.closed.Load() {
		t.Fatal("busy worker was not released after completion")
	}
}

func TestFailureRecovery(t *testing.T) {
	count := 0
	p := newPool(1, func(context.Context, string) (worker, error) {
		count++
		switch count {
		case 1:
			return nil, errors.New("missing assets")
		case 2:
			return &fakeWorker{infer: func(request) (reply, error) { return reply{}, io.ErrUnexpectedEOF }}, nil
		default:
			return &fakeWorker{}, nil
		}
	})
	defer p.stop()
	for i := 0; i < 4; i++ {
		_, err := p.run(context.Background(), "a", request{})
		if (err != nil) != (i < 2) {
			t.Fatalf("iteration %d: %v", i, err)
		}
	}
	if count != 3 {
		t.Fatalf("starts = %d", count)
	}
}
