package logstore

import (
	"context"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/logblock"
)

func sealedData(t *testing.T) ([]byte, int) {
	t.Helper()
	b, err := logblock.Seal("windows.security", "security", []logblock.Event{{Time: time.Now(), ID: "4624", Message: "x"}})
	if err != nil {
		t.Fatal(err)
	}
	return b.Data, b.Raw
}

func TestPoolOpensBlocksWithAtMostItsWorkers(t *testing.T) {
	data, raw := sealedData(t)
	p := NewPool(2, 1<<30)
	var wg sync.WaitGroup
	for range 40 {
		wg.Go(func() {
			evs, err := p.Open(context.Background(), "deflate", data, raw)
			if err != nil || len(evs) != 1 {
				t.Errorf("%v %d", err, len(evs))
			}
		})
	}
	wg.Wait()
	if p.running != 0 || p.queue.Len() != 0 || p.free != p.budget {
		t.Fatalf("the pool leaked: %d running, %d waiting, %d free of %d", p.running, p.queue.Len(), p.free, p.budget)
	}
}

func TestPoolMemoryBudgetHoldsBlocksBack(t *testing.T) {
	p := NewPool(8, 100<<10) // room for one 64 KiB block at a time
	var in, peak atomic.Int32
	hold := func() {
		if err := p.acquire(context.Background(), minBlockCost); err != nil {
			t.Error(err)
			return
		}
		n := in.Add(1)
		for {
			old := peak.Load()
			if n <= old || peak.CompareAndSwap(old, n) {
				break
			}
		}
		time.Sleep(2 * time.Millisecond)
		in.Add(-1)
		p.release(minBlockCost)
	}
	var wg sync.WaitGroup
	for range 12 {
		wg.Go(hold)
	}
	wg.Wait()
	if peak.Load() != 1 {
		t.Fatalf("%d blocks were open at once under a budget for one", peak.Load())
	}
}

func TestPoolWaitersGiveUpWhenTheirRequestEnds(t *testing.T) {
	p := NewPool(1, 1<<30)
	if err := p.acquire(context.Background(), minBlockCost); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	data, raw := sealedData(t)
	if _, err := p.Open(ctx, "deflate", data, raw); err == nil {
		t.Fatal("a waiting open did not stop with its request")
	}
	p.release(minBlockCost)
	if p.running != 0 || p.queue.Len() != 0 || p.free != p.budget {
		t.Fatalf("the pool leaked: %d running, %d waiting", p.running, p.queue.Len())
	}
	if _, err := p.Open(context.Background(), "deflate", data, raw); err != nil {
		t.Fatal(err)
	}
}
