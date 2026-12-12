package main

import (
	"context"
	"sync"
	"time"
)

type pressure string

const (
	normal   pressure = "normal"
	warning  pressure = "warning"
	critical pressure = "critical"
)

type worker interface {
	call(context.Context, request, emitChunk) (reply, error)
	close()
}
type factory func(context.Context, string) (worker, error)

type slot struct {
	engine worker
	retire bool
	busy   bool // includes time spent loading
	last   time.Time
	loads  int
}

type pool struct {
	mu      sync.Mutex
	slots   map[string]*slot
	changed chan struct{}
	start   factory
	limit   int
	level   pressure
	stopped bool
}

func newPool(limit int, start factory) *pool {
	return &pool{slots: make(map[string]*slot), changed: make(chan struct{}), start: start, limit: limit, level: normal}
}

// The mutex protects reservations, never model initialization or inference.
// Waiters recheck both capacity and ownership after every state change.
func (p *pool) acquire(ctx context.Context, id string) (*slot, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	for {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		if p.stopped || p.level == critical {
			return nil, problem(503, "Model loading paused during shutdown or critical memory pressure.")
		}
		s := p.slots[id]
		if s == nil {
			s = &slot{}
			p.slots[id] = s
		}
		if !s.busy && (s.engine != nil || p.trim(p.capacity()-1)) {
			s.busy = true
			return s, nil
		}
		ch := p.changed
		p.mu.Unlock()
		select {
		case <-ch:
		case <-ctx.Done():
		}
		p.mu.Lock()
	}
}

func (p *pool) run(ctx context.Context, id string, req request) (reply, error) {
	return p.execute(ctx, id, req, nil)
}

func (p *pool) execute(ctx context.Context, id string, req request, emit emitChunk) (reply, error) {
	req.Stream = emit != nil
	s, err := p.acquire(ctx, id)
	if err != nil {
		return reply{}, err
	}
	w := s.engine
	cold := w == nil
	if cold {
		w, err = p.start(ctx, id)
	}
	var out reply
	if err == nil {
		out, err = w.call(ctx, req, emit)
	}

	p.mu.Lock()
	if cold && w != nil {
		s.loads++
	}
	// A failed transport can leave half a frame on the wire. Never reuse it.
	if (err != nil || ctx.Err() != nil || s.retire) && w != nil {
		w.close()
		w = nil
	}
	s.engine, s.last, s.busy, s.retire = w, time.Now(), false, false
	p.trim(p.capacity())
	p.notify()
	p.mu.Unlock()
	if ctx.Err() != nil {
		return reply{}, ctx.Err()
	}
	if err == nil && out.Error != "" {
		err = problem(out.Status, out.Error)
	}
	return out, err
}

func (p *pool) capacity() int {
	if p.stopped || p.level == critical {
		return 0
	}
	if p.level == warning {
		return 1
	}
	return p.limit
}

func (p *pool) notify() {
	close(p.changed)
	p.changed = make(chan struct{})
}

// Eviction reaps the old process before releasing its capacity. Under
// pressure, busy slots are reconsidered when each request finishes.
func (p *pool) trim(limit int) bool {
	for {
		count := 0
		var oldest *slot
		for _, s := range p.slots {
			if s.busy {
				count++
				continue
			}
			if s.engine != nil {
				count++
				if oldest == nil || s.last.Before(oldest.last) {
					oldest = s
				}
			}
		}
		if count <= limit {
			return true
		}
		if oldest == nil {
			return false
		}
		oldest.engine.close()
		oldest.engine = nil
	}
}

func (p *pool) pressure(level pressure) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.level = level
	if level == critical {
		for _, s := range p.slots {
			s.retire = s.busy
		}
	}
	p.trim(p.capacity())
	p.notify()
}

func (p *pool) expire(before time.Time) {
	p.mu.Lock()
	defer p.mu.Unlock()
	for _, s := range p.slots {
		if !s.busy && s.engine != nil && s.last.Before(before) {
			s.engine.close()
			s.engine = nil
		}
	}
}

func (p *pool) stop() {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.stopped = true
	p.trim(0)
	p.notify()
}

func (p *pool) status() any {
	p.mu.Lock()
	defer p.mu.Unlock()
	models := map[string]any{}
	for _, id := range ids {
		state, loads := "cold", 0
		if s := p.slots[id]; s != nil {
			loads = s.loads
			if s.busy {
				state = "busy"
			} else if s.engine != nil {
				state = "idle"
			}
		}
		models[id] = map[string]any{"state": state, "loads": loads}
	}
	return map[string]any{"pressure": p.level, "capacity": p.capacity(), "models": models}
}
