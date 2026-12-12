package relay

import (
	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// The session wallpaper (ADR-0111) shows on a Remote Desktop app session that EasyRMM brokered to an installed device, for as
// long as the session's agent stream is attached. These are the count and the notice that carry that to the heartbeat answer.

// DeviceRDPSessions is how many Remote Desktop app sessions of a device have their agent attached and have not ended, and
// the operator of one of them (uuid.Nil when none).
func (s *Service) DeviceRDPSessions(device uuid.UUID) (int, uuid.UUID) {
	s.mu.Lock()
	defer s.mu.Unlock()
	n, op := 0, uuid.Nil
	for _, l := range s.live {
		if l.sess.Kind != hvaccess.KindDeviceRDP || l.sess.DeviceID != device {
			continue
		}
		select {
		case <-l.agentReady:
		default:
			continue
		}
		l.mu.Lock()
		closed := l.closed
		l.mu.Unlock()
		if !closed {
			n++
			op = l.sess.OperatorID
		}
	}
	return n, op
}

// OnDeviceRDPChange registers a function called when a device's count of attached Remote Desktop app sessions may have
// changed. It must return quickly. Call it once, before the service runs.
func (s *Service) OnDeviceRDPChange(f func(device uuid.UUID)) { s.rdpChanged = f }

func (s *Service) deviceRDPChanged(l *live) {
	if s.rdpChanged != nil && l.sess.Kind == hvaccess.KindDeviceRDP {
		s.rdpChanged(l.sess.DeviceID)
	}
}
