//go:build integration

package engine_test

import (
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/engine"
)

// A profile for one distribution family skips computers of another family, with a reason when none is left.
func TestScanSkipsComputersOfAnotherDistributionFamily(t *testing.T) {
	f := newFixture(t).loaded()
	admin := orgAdmin(f, "admin@example.com", f.acme)
	ubuntu := f.device(f.acme, f.hq, "A-UBU", "linux")
	rocky := f.device(f.acme, f.hq, "A-ROCKY", "linux")
	f.exec(`UPDATE devices SET os_description = 'Ubuntu 24.04.1 LTS' WHERE id = $1`, ubuntu)
	f.exec(`UPDATE devices SET os_description = 'Rocky Linux 9.4 (Blue Onyx)' WHERE id = $1`, rocky)

	// The RHEL profile refuses the Ubuntu computer, with the reason.
	_, err := f.svc.StartScan(f.ctx, admin, f.acme, engine.ScanInput{Profile: "linux-rhel-baseline", DeviceIDs: []uuid.UUID{ubuntu}})
	if !strings.Contains(fieldOf(err), "RHEL-family") {
		t.Errorf("RHEL profile on Ubuntu: %v", err)
	}
	// Chosen together, only the Rocky computer is scanned.
	sc, err := f.svc.StartScan(f.ctx, admin, f.acme, engine.ScanInput{Profile: "linux-rhel-baseline", DeviceIDs: []uuid.UUID{ubuntu, rocky}})
	if err != nil {
		t.Fatal(err)
	}
	if n := f.n(`SELECT count(DISTINCT device_id) FROM compliance_results WHERE scan_id = $1`, sc.ID); n > 1 {
		t.Errorf("%d computers in the scan", n)
	}
	if got := f.results(sc.ID, ubuntu); len(got) != 0 {
		t.Errorf("the Ubuntu computer was scanned with the RHEL profile: %v", got)
	}
	// The Debian profile takes the Ubuntu one; the all-Linux profile still takes both.
	if _, err := f.svc.StartScan(f.ctx, admin, f.acme, engine.ScanInput{Profile: "linux-debian-ubuntu-baseline", DeviceIDs: []uuid.UUID{rocky}}); !strings.Contains(fieldOf(err), "Debian-family") {
		t.Errorf("Debian profile on Rocky: %v", err)
	}
	if _, err := f.svc.StartScan(f.ctx, admin, f.acme, engine.ScanInput{Profile: "linux-server-baseline", DeviceIDs: []uuid.UUID{ubuntu, rocky}}); err != nil {
		t.Errorf("the profile with no family: %v", err)
	}
}

func fieldOf(err error) string {
	if e, ok := apperr.As(err); ok {
		return e.Fields["deviceIds"]
	}
	return ""
}
