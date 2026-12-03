package logstore

import (
	"container/list"
	"context"
	"runtime"
	"sync"

	"github.com/paulmataruso/easyrmm/internal/logblock"
)

// Limits of the server's decompression of stored blocks (ADR-0060, Searching
// and viewing): every search and export of every organization opens blocks
// through one pool, so that one organization's search cannot slow another's.
const (
	// PoolBudget is the memory the decompressed blocks held at once may take.
	PoolBudget = 512 << 20
	// minBlockCost is what a block is charged at least, whatever its size.
	minBlockCost = 64 << 10
)

// Pool opens blocks with a number of workers and a memory budget. Those
// waiting are served in turn, so searches share the workers and the budget
// instead of one taking them all.
type Pool struct {
	workers int

	mu      sync.Mutex
	running int
	budget  int64
	free    int64
	queue   *list.List // of *waiter, oldest first
}

type waiter struct {
	cost  int64
	ready chan struct{}
}

// NewPool makes a pool of workers (at least 1) and a budget in bytes of
// decompressed blocks (at least one block's worth).
func NewPool(workers int, budget int64) *Pool {
	return &Pool{workers: max(workers, 1), budget: max(budget, minBlockCost), free: max(budget, minBlockCost), queue: list.New()}
}

// DefaultPool is half the server's processors and PoolBudget.
func DefaultPool() *Pool { return NewPool(runtime.GOMAXPROCS(0)/2, PoolBudget) }

// Workers returns the number of workers.
func (p *Pool) Workers() int { return p.workers }

// Open decompresses a block, once a worker and the memory for rawBytes are
// free. It returns early with ctx's error when ctx ends while it waits.
func (p *Pool) Open(ctx context.Context, codec string, data []byte, rawBytes int) ([]logblock.Event, error) {
	cost := min(max(int64(rawBytes), minBlockCost), p.budget)
	if err := p.acquire(ctx, cost); err != nil {
		return nil, err
	}
	defer p.release(cost)
	return logblock.Open(codec, data)
}

func (p *Pool) acquire(ctx context.Context, cost int64) error {
	p.mu.Lock()
	if p.queue.Len() == 0 && p.running < p.workers && p.free >= cost {
		p.running++
		p.free -= cost
		p.mu.Unlock()
		return nil
	}
	w := &waiter{cost: cost, ready: make(chan struct{})}
	el := p.queue.PushBack(w)
	p.mu.Unlock()
	select {
	case <-w.ready:
		return nil
	case <-ctx.Done():
		p.mu.Lock()
		select {
		case <-w.ready: // granted as it gave up: give it back
			p.mu.Unlock()
			p.release(cost)
		default:
			p.queue.Remove(el)
			p.grant()
			p.mu.Unlock()
		}
		return ctx.Err()
	}
}

func (p *Pool) release(cost int64) {
	p.mu.Lock()
	p.running--
	p.free += cost
	p.grant()
	p.mu.Unlock()
}

// grant serves the queue's front while it fits. Called with mu held.
func (p *Pool) grant() {
	for el := p.queue.Front(); el != nil; el = p.queue.Front() {
		w := el.Value.(*waiter)
		if p.running >= p.workers || p.free < w.cost {
			return
		}
		p.queue.Remove(el)
		p.running++
		p.free -= w.cost
		close(w.ready)
	}
}
