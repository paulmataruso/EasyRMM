//go:build integration

package monitoring

import (
	"strings"
	"testing"
)

// Warranty and operating system support alerts (ADR-0118), from the dates on
// the device's asset record.
func TestLifecycleAlerts(t *testing.T) {
	f := newFixture(t)
	dev := f.device(f.acme, f.hq, "pc-01", 0)
	asset := f.id(`INSERT INTO assets (organization_id, site_id, device_id) VALUES ($1, $2, $3) RETURNING id`, f.acme, f.hq, dev)

	// No dates: unknown is not ended.
	f.evaluate()
	open := func() []*Alert {
		var out []*Alert
		for _, a := range f.alerts(FilterActive) {
			if a.Kind == KindWarranty || a.Kind == KindOSSupport {
				out = append(out, a)
			}
		}
		return out
	}
	if got := open(); len(got) != 0 {
		t.Fatalf("alerts without dates: %+v", got)
	}

	// A warranty inside the default 30 days, and support that has ended.
	f.exec(`UPDATE assets SET warranty_expiry = current_date + 10, os_eol_date = current_date - 5 WHERE id = $1`, asset)
	f.evaluate()
	got := open()
	if len(got) != 2 {
		t.Fatalf("alerts: %+v", got)
	}
	for _, a := range got {
		want, days := "ends on", 10.0
		if a.Kind == KindOSSupport {
			want, days = "ended on", -5.0
		}
		if !strings.Contains(a.Detail, want) || a.LastValue != days {
			t.Errorf("%s: %q %v", a.Kind, a.Detail, a.LastValue)
		}
	}
	if r := f.evaluate(); r.Opened != 0 || r.Resolved != 0 {
		t.Fatalf("a second evaluation changed %+v", r)
	}

	// A renewal further off than the threshold resolves; a retired asset
	// resolves the other.
	f.exec(`UPDATE assets SET warranty_expiry = current_date + 400 WHERE id = $1`, asset)
	f.evaluate()
	if got := open(); len(got) != 1 || got[0].Kind != KindOSSupport {
		t.Fatalf("after a renewal: %+v", got)
	}
	f.exec(`UPDATE assets SET status = 'retired' WHERE id = $1`, asset)
	f.evaluate()
	if got := open(); len(got) != 0 {
		t.Fatalf("after retiring: %+v", got)
	}
}
