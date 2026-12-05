//go:build windows

package logcollect

import (
	"context"
	"time"

	"golang.org/x/sys/windows/svc"
)

// stopWait is how long a stopping collector has to finish its pass: Windows
// kills a service that says nothing for its wait hint.
const stopWait = 20 * time.Second

// RunService runs work as the Windows service name until the service manager
// stops it. A work that ends with an error makes the service exit with a
// failure code, so that the manager's recovery starts it again.
func RunService(name string, work func(ctx context.Context) error) error {
	return svc.Run(name, &service{work: work})
}

type service struct {
	work func(ctx context.Context) error
}

// Execute implements svc.Handler.
func (s *service) Execute(_ []string, req <-chan svc.ChangeRequest, status chan<- svc.Status) (bool, uint32) {
	status <- svc.Status{State: svc.StartPending}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- s.work(ctx) }()
	status <- svc.Status{State: svc.Running, Accepts: svc.AcceptStop | svc.AcceptShutdown}
	for {
		select {
		case err := <-done:
			if err != nil {
				return true, 1
			}
			return false, 0
		case c := <-req:
			switch c.Cmd {
			case svc.Interrogate:
				status <- c.CurrentStatus
			case svc.Stop, svc.Shutdown:
				status <- svc.Status{State: svc.StopPending, WaitHint: uint32(stopWait.Milliseconds() + 5000)}
				cancel()
				select {
				case <-done:
				case <-time.After(stopWait):
				}
				return false, 0
			}
		}
	}
}
