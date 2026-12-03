package audit

import (
	"strings"
	"testing"
)

func TestParseHead(t *testing.T) {
	hash := strings.Repeat("ab", 32)
	for _, tc := range []struct {
		in      string
		want    Head
		wantErr bool
	}{
		{in: "5:" + hash, want: Head{ID: 5, Hash: hash}},
		{in: "0:none", want: Head{}},
		{in: "17:none", want: Head{ID: 17}},
		{in: "17", wantErr: true},
		{in: "x:none", wantErr: true},
		{in: "-1:none", wantErr: true},
		{in: "5:ABCD", wantErr: true},
		{in: "5:" + strings.ToUpper(hash), wantErr: true},
		{in: "9007199254740992:none", wantErr: true},
		{in: "9007199254740991:none", want: Head{ID: 9007199254740991}},
	} {
		got, err := ParseHead(tc.in)
		if (err != nil) != tc.wantErr || (err == nil && got != tc.want) {
			t.Errorf("ParseHead(%q) = %+v, %v", tc.in, got, err)
		}
		if err == nil {
			if again, err := ParseHead(got.String()); err != nil || again != got {
				t.Errorf("%q does not round-trip: %v %v", tc.in, again, err)
			}
		}
	}
}

func TestFillRestore(t *testing.T) {
	for _, tc := range []struct {
		name    string
		action  string
		details map[string]any
		want    string
	}{
		{"unknown", "audit_log.restored", map[string]any{"discarded": nil, "nothingDiscarded": false}, "unknown"},
		{"discarded", "audit_log.restored", map[string]any{"discarded": map[string]any{"lastId": 5.0}}, "yes"},
		{"move", "audit_log.restored", map[string]any{"discarded": map[string]any{"lastId": 5.0}, "nothingDiscarded": true}, "no"},
		{"rollback, head known", "updater.rolled_back", map[string]any{"discardedHead": "ab"}, "yes"},
		{"rollback, head none", "updater.rolled_back", map[string]any{"discardedHead": "none"}, "yes"},
		{"rollback, head unknown", "updater.rolled_back", map[string]any{"discardedHead": "unknown"}, "unknown"},
	} {
		r := Restore{Action: tc.action}
		fillRestore(&r, tc.details)
		if r.Discarded != tc.want {
			t.Errorf("%s: discarded = %q, want %q", tc.name, r.Discarded, tc.want)
		}
	}
	r := Restore{}
	fillRestore(&r, map[string]any{
		"resumesAfter": map[string]any{"id": 40.0, "occurredAt": "2026-11-20T09:00:00.5Z"}, "firstAfterId": 41.0,
	})
	if r.ResumesAfter == nil || r.ResumesAfter.ID != 40 || r.ResumesAfter.OccurredAt.IsZero() || r.FirstAfterID == nil || *r.FirstAfterID != 41 {
		t.Errorf("%+v", r)
	}
}
