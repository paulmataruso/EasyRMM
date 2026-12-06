//go:build !windows

package host

import (
	"context"
	"errors"
	"fmt"
	"os/exec"
	"time"
)

// lookPath finds a program; tests replace it.
var lookPath = exec.LookPath

// ErrNoTimer is returned where systemd-run or systemctl is missing.
var ErrNoTimer = errors.New("systemd-run is not available on this computer")

// ScheduleRestart has systemd restart the unit RestartDelay from now, from a
// timer of its own, so that it happens whatever becomes of the agent.
func (s Systemd) ScheduleRestart(ctx context.Context, svc Service) error {
	run, err := lookPath("systemd-run")
	if err != nil {
		return ErrNoTimer
	}
	ctl, err := lookPath("systemctl")
	if err != nil {
		return ErrNoTimer
	}
	if _, err := s.Run(ctx, run, systemdRestart(ctl, svc.Name, time.Now())...); err != nil {
		return fmt.Errorf("scheduling the restart: %w", err)
	}
	return nil
}

// Systemd restarts a unit through a transient timer.
var _ RestartScheduler = Systemd{}
