package relay

import (
	"sync"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

func TestDeviceRDPSessionsCountsOnlyAttachedLiveSessionsOfThatDevice(t *testing.T) {
	dev, other, op := uuid.New(), uuid.New(), uuid.New()
	mk := func(kind string, d uuid.UUID, attached, closed bool) *live {
		l := &live{sess: Session{Kind: kind, DeviceID: d, OperatorID: op}, agentReady: make(chan struct{}), closed: closed}
		if attached {
			close(l.agentReady)
		}
		return l
	}
	s := &Service{live: map[uuid.UUID]*live{
		uuid.New(): mk(hvaccess.KindDeviceRDP, dev, true, false),
		uuid.New(): mk(hvaccess.KindDeviceRDP, dev, false, false), // the agent has not attached
		uuid.New(): mk(hvaccess.KindDeviceRDP, dev, true, true),   // ending
		uuid.New(): mk(hvaccess.KindDeviceRDP, other, true, false),
		uuid.New(): mk(hvaccess.KindConsole, dev, true, false),
	}}
	if n, who := s.DeviceRDPSessions(dev); n != 1 || who != op {
		t.Fatalf("got %d %v", n, who)
	}
	var mu sync.Mutex
	var told []uuid.UUID
	s.OnDeviceRDPChange(func(d uuid.UUID) { mu.Lock(); told = append(told, d); mu.Unlock() })
	s.deviceRDPChanged(mk(hvaccess.KindConsole, dev, true, false))
	s.deviceRDPChanged(mk(hvaccess.KindDeviceRDP, dev, true, false))
	if len(told) != 1 || told[0] != dev {
		t.Fatalf("told %v", told)
	}
}
