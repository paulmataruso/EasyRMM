//go:build integration

package jobs

import (
	"crypto/rand"
	"encoding/json"
	"io"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/roles"
)

// An NTFS edit runs alone on a computer, and its old ACL reaches the audit row.
func TestWinmodNtfsOneAtATimeAndAudit(t *testing.T) {
	f := newFixture(t)
	cat, err := winmod.NewCatalog(roles.Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: raw})
	if err != nil {
		t.Fatal(err)
	}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	f.svc.SetWinmod(cat, modules.New(f.db, audit.New(f.db, time.Now), log), sealer)
	f.svc.SetStepUp(stepUpStub{})
	admin := f.user("o@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	dev := f.winmodDevice("HQ-FS", "windows")
	other := f.winmodDevice("HQ-FS2", "windows")

	set := func(device string, account string) (*WinmodRun, error) {
		id := dev
		if device != "HQ-FS" {
			id = other
		}
		p := `{"device":"` + device + `","path":"D:\\Shares\\Finance","account":"` + account + `","right":"Read","type":"Allow","appliesTo":"folder_only"}`
		return f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: id, Action: "file_shares.ntfs_ace_set", Params: json.RawMessage(p), Confirm: "file_shares.ntfs_ace_set:" + device})
	}
	first, err := set("HQ-FS", `CORP\\alice`)
	if err != nil {
		t.Fatal(err)
	}
	// A second edit, of either kind, on the same computer is refused while the first waits or runs.
	_, err = set("HQ-FS", `CORP\\bob`)
	if e, ok := apperr.As(err); !ok || e.Code != "busy" {
		t.Fatalf("a second NTFS edit: %v", err)
	}
	rm := `{"device":"HQ-FS","path":"D:\\Shares\\Finance","account":"CORP\\alice"}`
	if _, err := f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: dev, Action: "file_shares.ntfs_ace_remove", Params: json.RawMessage(rm), Confirm: "file_shares.ntfs_ace_remove:HQ-FS"}); err == nil {
		t.Fatal("a remove ran beside an edit")
	}
	// Another computer, and reads, are not held.
	if _, err := set("HQ-FS2", `CORP\\alice`); err != nil {
		t.Errorf("another computer: %v", err)
	}
	if _, err := f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: dev, Action: "file_shares.ntfs_preview", Params: json.RawMessage(`{"path":"D:\\Shares\\Finance"}`)}); err != nil {
		t.Errorf("a read beside an edit: %v", err)
	}

	// The first one ends with the old ACL in its result: the audit row keeps it.
	sddl := `O:BAD:PAI(A;OICI;FA;;;SY)`
	f.finish(dev, first.RunID, `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"done":true,"previousSddl":"`+sddl+`"},"error":null}`+"\n", "")
	got := f.str(`SELECT details::text FROM audit_log WHERE action = 'winmod.file_shares.ntfs_ace_set.result'`)
	if !strings.Contains(got, `"previousSddl"`) || !strings.Contains(got, "OICI") {
		t.Errorf("the audit row lacks the old ACL: %s", got)
	}
	// Done, the next edit runs.
	if _, err := set("HQ-FS", `CORP\\bob`); err != nil {
		t.Errorf("after the first ended: %v", err)
	}
}
