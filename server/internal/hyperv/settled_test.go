package hyperv

import (
	"encoding/json"
	"testing"
)

func TestSettledSafe(t *testing.T) {
	text := func(v any) string {
		b, _ := v.([]byte)
		return string(b)
	}
	granted := json.RawMessage(`{"code":"tpm_grant.granted_off","text":"The virtual machine is off."}`)
	await := json.RawMessage(`{"code":"migrate_receive.await","text":"This host holds restarts."}`)
	for _, c := range []struct {
		name, state string
		safe        json.RawMessage
		why, want   string
	}{
		{"succeeded keeps none", StateSucceeded, granted, "", ""},
		{"rolled back keeps none", StateRolledBack, granted, "", ""},
		{"failed keeps where it stopped", StateFailed, granted, "x", string(granted)},
		{"no safe state", StateFailed, json.RawMessage(`null`), "", ""},
		{"released", StateFailed, await, "Released.", `{"code":"migrate_receive.released","text":"Released."}`},
		{"closed while waiting", StateAbandoned, await, "", `{"code":"migrate_receive.released","text":"This host no longer waits for the other one, and holds no restarts."}`},
	} {
		if got := text(settledSafe("migrate_receive", c.state, c.safe, c.why)); got != c.want {
			t.Errorf("%s: %q, want %q", c.name, got, c.want)
		}
	}
}
