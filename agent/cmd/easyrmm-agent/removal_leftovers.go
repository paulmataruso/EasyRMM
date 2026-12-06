package main

import (
	"os"
	"path/filepath"
)

// removeLeftovers deletes what the agent's uninstall leaves beside its state
// folder under ProgramData\EasyRMM (root): the hardening script's lock file
// and, when that leaves it empty, the Hardening folder, the log collector's
// Collect folder when it is empty (the uninstall deletes its contents), and
// root itself when nothing else is in it. The hardening manifest, which records what the
// script changed on this computer, is not touched, and neither is any folder
// that still holds something. Failures are not reported: a leftover folder
// harms nothing.
func removeLeftovers(root string) {
	// The runner, journal and holds of Hyper-V, and a change record or CA restore, stay while an operation is open (removeHostRun).
	removeHostRun()
	if root == "" || filepath.Base(root) != "EasyRMM" {
		return
	}
	hardening := filepath.Join(root, "Hardening")
	_ = os.Remove(filepath.Join(hardening, "lock"))
	_ = os.Remove(hardening)
	_ = os.Remove(filepath.Join(root, "Collect"))
	_ = os.Remove(root)
}
