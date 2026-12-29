package hyperv

import "testing"

// TestWave2ActionsAreRegistered holds the aggregated list to the Hyper-V wave 2 actions: external switches, ISO images
// and Replica must each be reachable, or a package could be built and never offered.
func TestWave2ActionsAreRegistered(t *testing.T) {
	have := map[string]bool{}
	for _, a := range Actions() {
		have[a.Name] = true
	}
	for _, n := range []string{
		"switch_external_create", "switch_external_set", "switch_external_remove",
		"iso_list", "iso_fetch", "iso_attach", "iso_eject", "iso_delete",
		"replica_status", "replica_configure_host", "replica_unconfigure_host", "replica_enable", "replica_failover_test",
		"replica_failover_planned", "replica_reverse", "replica_remove", "replica_suspend", "replica_resume", "replica_resync",
		"replica_recovery_points",
	} {
		if !have["hyperv."+n] {
			t.Errorf("hyperv.%s is not in Actions()", n)
		}
	}
}
