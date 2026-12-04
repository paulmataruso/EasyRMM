package keystore

import (
	"testing"
	"time"
)

func TestRetentionOfOldKEKVersions(t *testing.T) {
	day := 24 * time.Hour
	t0 := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	at := func(d int) *time.Time { v := t0.Add(time.Duration(d) * day); return &v }
	st := Status{Primary: 3, Versions: []KEKVersion{
		{Version: 1, State: "active", RecoveryVerifiedAt: at(0)},
		{Version: 2, State: "active", RecoveryVerifiedAt: at(10)},
		{Version: 3, State: "active", RecoveryVerifiedAt: at(20)},
		{Version: 4, State: "pending"},
	}}
	got := retentionOf(st, []KEKUse{{Version: 2, Keys: 1}, {Version: 3, Keys: 5}}, t0.Add(45*day))
	if len(got) != 2 {
		t.Fatalf("only versions older than the primary are listed: %+v", got)
	}
	// Version 1 was taken over at day 10: free from day 40, and no key uses it.
	if got[0].Version != 1 || !got[0].Destroyable || !got[0].DestroyableAfter.Equal(*at(40)) {
		t.Errorf("v1: %+v", got[0])
	}
	// Version 2 was taken over at day 20 and a key still uses it.
	if got[1].Version != 2 || got[1].Destroyable || got[1].Keys != 1 {
		t.Errorf("v2: %+v", got[1])
	}
	// Inside the retention nothing may go.
	for _, r := range retentionOf(st, nil, t0.Add(30*day)) {
		if r.Version == 2 && r.Destroyable {
			t.Errorf("v2 destroyable inside the retention: %+v", r)
		}
	}
}
