package quickassist

import (
	"context"
	"sync"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Event says a session of an organization changed. The console reads it as
// "ask again"; it carries no session data.
type Event struct {
	Organization uuid.UUID `json:"organizationId"`
	Session      uuid.UUID `json:"sessionId"`
	State        string    `json:"state"`
}

// eventHub passes session changes to the console's open streams on this
// server. A stream that is slow loses events once its buffer is full; it
// still has some waiting, and the console asks again on any event.
type eventHub struct {
	mu   sync.Mutex
	subs map[chan Event]uuid.UUID
}

// Watch is Subscribe for a caller who may see the organization's sessions.
func (s *Service) Watch(_ context.Context, c access.Caller, org uuid.UUID) (<-chan Event, func(), error) {
	if err := c.Require(rbac.PermQAView, rbac.Org(org)); err != nil {
		return nil, nil, err
	}
	ch, cancel := s.Subscribe(org)
	return ch, cancel, nil
}

// Subscribe returns the changes of one organization's sessions and a function
// that ends the subscription. The caller has checked the right to see them.
func (s *Service) Subscribe(org uuid.UUID) (<-chan Event, func()) {
	ch := make(chan Event, 16)
	s.hub.mu.Lock()
	if s.hub.subs == nil {
		s.hub.subs = map[chan Event]uuid.UUID{}
	}
	s.hub.subs[ch] = org
	s.hub.mu.Unlock()
	return ch, func() {
		s.hub.mu.Lock()
		delete(s.hub.subs, ch)
		s.hub.mu.Unlock()
	}
}

// notify tells the streams of org that a session changed. It never blocks. A
// nil org is every organization (the sweep).
func (s *Service) notify(org, session uuid.UUID, state string) {
	// The Direct relay's open streams check the session again.
	s.relay.pokeSession(session)
	s.hub.mu.Lock()
	defer s.hub.mu.Unlock()
	for ch, o := range s.hub.subs {
		if org != uuid.Nil && o != org {
			continue
		}
		select {
		case ch <- Event{Organization: org, Session: session, State: state}:
		default:
		}
	}
}
