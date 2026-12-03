package app

import (
	"os"
	"syscall"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/config"
)

// restartServer makes the server stop the way `docker stop` does, a moment
// later so that the answer that asked for it is sent first. The deployment's
// restart policy (unless-stopped) starts it again, and it then serves what the
// database holds: the replaced certificate authority (ADR-0057).
func restartServer() {
	time.AfterFunc(2*time.Second, func() {
		if p, err := os.FindProcess(os.Getpid()); err == nil {
			_ = p.Signal(syscall.SIGTERM)
		}
	})
}

// originHosts are the host names and addresses agents reach the server by.
func originHosts(cfg *config.Config) []string {
	var out []string
	for _, o := range cfg.Origins() {
		h := o.Console.Hostname()
		if h != "" {
			out = append(out, h)
		}
	}
	return out
}
