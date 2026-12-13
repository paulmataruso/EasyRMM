//go:build integration

package linuxssh

import (
	"testing"
)

// What the agent printed on a real computer goes through the result hook as it came: every sealed key is stored as a
// credential and as a row of ssh_keys (rc.39 answered the agent's report with a 500 instead, so nothing reached the
// keystore).
func TestAgentAnswersReachTheKeystore(t *testing.T) {
	f := newFx(t)
	dev := f.device(f.hq, "linux-b")
	for _, c := range []struct {
		action string
		kind   string
		rows   int
	}{{ActHostKeyBackup, "ssh_host_key", 3}, {ActUserKeyGenerate, "ssh_key", 1}, {ActUserKeyBackup, "ssh_key", 1}} {
		data := fixture(t, c.action)
		if err := f.hook(f.event(t, c.action, dev, `{}`, data)); err != nil {
			t.Fatalf("%s: the hook refused what the agent printed: %v", c.action, err)
		}
		if n := f.count(`SELECT count(*) FROM credentials WHERE kind = $1`, c.kind); n < 1 {
			t.Errorf("%s: no %s credential stored", c.action, c.kind)
		}
	}
	if n := f.count(`SELECT count(*) FROM ssh_keys WHERE device_id = $1 AND credential_id IS NOT NULL`, dev); n != 4 {
		t.Errorf("%d keys are kept with their sealed credential, want 4 (three host keys and the user's pair)", n)
	}
}
