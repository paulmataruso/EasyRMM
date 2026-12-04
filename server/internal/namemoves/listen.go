package namemoves

import (
	"context"
	"time"
)

// notifyChannel is the PostgreSQL channel a change to name_moves notifies
// (migration 00174).
const notifyChannel = "name_moves"

// cacheListening is how long the moves are kept while the server hears
// changes: a notification drops the cache at once, so this only bounds what a
// lost one costs. Without Listen the cache lasts cacheFor.
const cacheListening = time.Minute

// Listen follows PostgreSQL's NOTIFY until ctx ends: a move changed on this or
// another server, so the cached view is dropped and the next reader sees it. A
// notification is lost while the connection is down, so the cache is dropped
// after every reconnection too, and expires after cacheListening anyway.
func (s *Service) Listen(ctx context.Context) {
	for ctx.Err() == nil {
		s.listenOnce(ctx)
		s.listening.Store(false)
		s.forget()
		select {
		case <-ctx.Done():
		case <-time.After(5 * time.Second):
		}
	}
}

func (s *Service) listenOnce(ctx context.Context) {
	c, err := s.d.DB.Pool.Acquire(ctx)
	if err != nil {
		return
	}
	conn := c.Hijack()
	defer func() {
		cctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = conn.Close(cctx)
	}()
	if _, err := conn.Exec(ctx, `LISTEN `+notifyChannel); err != nil {
		return
	}
	s.forget()
	s.listening.Store(true)
	for {
		if _, err := conn.WaitForNotification(ctx); err != nil {
			return
		}
		s.forget()
		if s.d.OnChange != nil {
			s.d.OnChange()
		}
	}
}
