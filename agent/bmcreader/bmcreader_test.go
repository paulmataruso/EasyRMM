package bmcreader

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"testing"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

type fakeServer struct {
	targets agentproto.BMCTargets
	err     error
	sendErr error
	sent    []agentproto.BMCReadings
}

func (f *fakeServer) BMCTargets(context.Context) (agentproto.BMCTargets, error) {
	return f.targets, f.err
}

func (f *fakeServer) BMCReadings(_ context.Context, r agentproto.BMCReadings) error {
	f.sent = append(f.sent, r)
	return f.sendErr
}

func reader(s *fakeServer, rd func(context.Context, agentproto.BMCTarget) *agentproto.RedfishReport) *Reader {
	return &Reader{Server: s, Log: slog.New(slog.NewTextHandler(io.Discard, nil)), Read: rd}
}

// A computer that is not the reader is told of no controllers and sends nothing.
func TestNothingToRead(t *testing.T) {
	s := &fakeServer{}
	reader(s, func(context.Context, agentproto.BMCTarget) *agentproto.RedfishReport {
		t.Error("read a controller although there was none")
		return nil
	}).Run(context.Background())
	if len(s.sent) != 0 {
		t.Errorf("sent %d requests", len(s.sent))
	}
}

// Every controller is read with its own address, account and pin, and the
// readings go back in one request, each under its controller's ID.
func TestReadsEveryTarget(t *testing.T) {
	s := &fakeServer{targets: agentproto.BMCTargets{Targets: []agentproto.BMCTarget{
		{ID: "a", Address: "10.0.0.5", Username: "u1", Password: "p1", Pin: "pin"},
		{ID: "b", Address: "10.0.0.6:8443", Username: "u2", Password: "p2"},
	}}}
	var seen []agentproto.BMCTarget
	reader(s, func(_ context.Context, t agentproto.BMCTarget) *agentproto.RedfishReport {
		seen = append(seen, t)
		if t.ID == "b" {
			return &agentproto.RedfishReport{Section: agentproto.Section{State: agentproto.FactUnknown, Reason: agentproto.ReasonTimeout}}
		}
		return &agentproto.RedfishReport{Section: agentproto.Section{State: agentproto.FactRead}, Model: "M", Fingerprint: "ff"}
	}).Run(context.Background())
	if len(seen) != 2 || seen[0].Password != "p1" || seen[0].Pin != "pin" || seen[1].Address != "10.0.0.6:8443" {
		t.Fatalf("read %+v", seen)
	}
	if len(s.sent) != 1 || len(s.sent[0].Readings) != 2 {
		t.Fatalf("sent %+v", s.sent)
	}
	got := s.sent[0].Readings
	if got[0].ID != "a" || got[0].Report.Model != "M" || got[1].ID != "b" || got[1].Report.Reason != agentproto.ReasonTimeout {
		t.Errorf("readings %+v", got)
	}
}

// A server that does not know the endpoint, or a send that fails, drops the
// reading without a panic or a retry.
func TestDropsWhatCannotBeSent(t *testing.T) {
	s := &fakeServer{err: &client.Error{Status: 404}}
	reader(s, nil).Run(context.Background())
	s = &fakeServer{err: errors.New("down")}
	reader(s, nil).Run(context.Background())
	s = &fakeServer{targets: agentproto.BMCTargets{Targets: []agentproto.BMCTarget{{ID: "a"}}}, sendErr: errors.New("down")}
	reader(s, func(context.Context, agentproto.BMCTarget) *agentproto.RedfishReport {
		return &agentproto.RedfishReport{}
	}).Run(context.Background())
	if len(s.sent) != 1 {
		t.Errorf("sent %d", len(s.sent))
	}
}

// A stopped agent reads nothing more.
func TestStopsWhenCancelled(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	s := &fakeServer{targets: agentproto.BMCTargets{Targets: []agentproto.BMCTarget{{ID: "a"}, {ID: "b"}}}}
	n := 0
	reader(s, func(context.Context, agentproto.BMCTarget) *agentproto.RedfishReport {
		n++
		cancel()
		return &agentproto.RedfishReport{}
	}).Run(ctx)
	if n != 1 || len(s.sent) != 0 {
		t.Errorf("read %d controllers, sent %d", n, len(s.sent))
	}
}
