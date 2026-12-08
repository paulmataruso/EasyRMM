//go:build integration

package relay

import (
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// An idle screen with the real guacd 1.6.0: the viewer sends nothing but its own ping and the answer to guacd's sync, as a page
// does when nobody touches it. guacd drops a client that is silent for 15 s (error 776, "Aborted. See logs."); the server's nop
// every 5 s keeps it. The session must live well past 15 s, and past the old 30 s cut (the stand-in answers the pings).
func TestRealGuacdIdleScreenStaysUp(t *testing.T) {
	e, target := realGuacdEnv(t)
	in := e.guestIn(e.vm, e.admin, "10.77.0.11")
	in.Credential = CredentialInput{Username: envOr("EASYRMM_TEST_XRDP_USER", "ubuntu"), Password: hvaccess.Secret(envOr("EASYRMM_TEST_XRDP_PASS", "ubuntu"))}
	in.Size = Size{Width: 1024, Height: 768}
	o := e.open(e.admin, in)
	e.startStandIn(o, hvaccess.KindGuestRDP, e.vm, target)
	e.as(e.admin)
	br, resp, err := e.dialBrowser(o.res.SessionID, o.res.Ticket, e.srv.URL)
	closeBody(resp)
	if err != nil {
		t.Fatal(err)
	}
	_ = br.next(t)
	watchFrames(t, br, time.Now(), 40*time.Second)
	idle := 40 * time.Second
	start := time.Now()
	for time.Since(start) < idle {
		br.send(t, []byte("0.,4.ping;")) // the tunnel's own ping, answered by the server
		select {
		case f, ok := <-br.frames:
			if !ok {
				code, reason := br.closeCode(t)
				t.Fatalf("the viewer stream closed %s into the idle time: %d %s", time.Since(start).Round(time.Second), code, reason)
			}
			if strings.HasPrefix(f, "5.error,") {
				t.Fatalf("guacd sent an error: %s", f)
			}
			if strings.HasPrefix(f, "4.sync,") {
				if parts := strings.SplitN(strings.TrimSuffix(f, ";"), ",", 3); len(parts) >= 2 {
					br.send(t, []byte("4.sync,"+parts[1]+";"))
				}
			}
		case <-time.After(time.Second):
		}
	}
	if st, _ := e.sessionRow(o.res.SessionID); st != "open" {
		t.Errorf("state %s after %s idle", st, idle)
	}
}
