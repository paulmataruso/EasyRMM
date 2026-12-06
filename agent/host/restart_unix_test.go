//go:build !windows

package host

import (
	"context"
	"errors"
	"testing"
)

func TestScheduleRestartRunsSystemdRun(t *testing.T) {
	var got []string
	s := Systemd{Run: func(_ context.Context, name string, args ...string) ([]byte, error) {
		got = append([]string{name}, args...)
		return nil, nil
	}}
	old := lookPath
	t.Cleanup(func() { lookPath = old })
	lookPath = func(f string) (string, error) { return "/usr/bin/" + f, nil }
	if err := s.ScheduleRestart(context.Background(), Service{Name: "easyrmm-agent.service"}); err != nil {
		t.Fatal(err)
	}
	if len(got) == 0 || got[0] != "/usr/bin/systemd-run" || got[len(got)-3] != "/usr/bin/systemctl" || got[len(got)-1] != "easyrmm-agent.service" {
		t.Errorf("ran %v", got)
	}

	lookPath = func(string) (string, error) { return "", errors.New("not found") }
	if err := s.ScheduleRestart(context.Background(), Service{Name: "x.service"}); !errors.Is(err, ErrNoTimer) {
		t.Errorf("without systemd-run: %v", err)
	}
}
