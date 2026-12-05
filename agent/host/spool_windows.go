//go:build windows

package host

import (
	"cmp"
	"os"
	"path/filepath"
	"strings"
)

// spoolRights is what the collector's account holds in its spool: read, write
// and delete, no change of the access list and no ownership.
const spoolRights = "0x1301bf"

// spoolDACL is the protected access list of the collector's spool: SYSTEM
// and Administrators in full, and one more account, the collector's, with
// spoolRights.
func spoolDACL(sid string) string {
	return protectedDACL + "(A;OICI;" + spoolRights + ";;;" + sid + ")"
}

// ProtectSpool makes dir, the collector's spool, a folder only administrators
// made, which SYSTEM and Administrators control and the account with the
// SID sid reads and writes: the agent's state beside it is not reachable by
// that account. A folder someone else made beforehand is moved aside, as
// Protect does.
func ProtectSpool(dir, sid string) error {
	return protectSpool(dir, cmp.Or(os.Getenv("ProgramData"), `C:\ProgramData`), sid)
}

func protectSpool(dir, shared, sid string) error {
	dir, shared = filepath.Clean(dir), filepath.Clean(shared)
	rel, err := filepath.Rel(shared, dir)
	if err != nil || rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		if err := os.MkdirAll(filepath.Dir(dir), 0o755); err != nil { //nolint:gosec // only the last folder is the agent's own
			return err
		}
	} else if err := protect(filepath.Dir(dir), shared); err != nil {
		return err
	}
	_, _, err = trustedFolderACL(dir, spoolDACL(sid), false)
	return err
}
