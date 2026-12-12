package escrow_test

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/agent/escrow"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

type changeOut struct {
	OK      bool                             `json:"ok"`
	Version int                              `json:"version"`
	Data    agentproto.BitLockerChangeResult `json:"data"`
	Error   struct{ Code, Message string }   `json:"error"`
}

func (f *fx) change(action string, p agentproto.BitLockerChangeParams) changeOut {
	f.t.Helper()
	line := f.a.ChangeBitLocker(context.Background(), action, p)
	body, ok := strings.CutPrefix(strings.TrimSpace(line), agentproto.NativeResultPrefix)
	if !ok {
		f.t.Fatalf("not a result line: %q", line)
	}
	var out changeOut
	if err := json.Unmarshal([]byte(body), &out); err != nil {
		f.t.Fatal(err)
	}
	return out
}

const oldProt = "{OLD1}"

// encryptedFx is managerFx over a volume that BitLocker is on, with one recovery password.
func encryptedFx(t *testing.T) (*fx, *stubManager) {
	f, m := managerFx(t)
	f.reader.volumes = []escrow.Volume{{ID: mgrVol, Mount: "C:", Status: "encrypted", Protectors: []string{oldProt}}}
	m.vol = &escrow.VolumeInfo{ID: mgrVol, Mount: "C:", Status: "encrypted", Protectors: []string{oldProt}, AnyProtectors: true}
	return f, m
}

func cp(extra func(*agentproto.BitLockerChangeParams)) agentproto.BitLockerChangeParams {
	p := agentproto.BitLockerChangeParams{Computer: computer, Volume: "C:"}
	if extra != nil {
		extra(&p)
	}
	return p
}

func TestSuspendResumeAndDecryptCallWindowsOnce(t *testing.T) {
	f, m := encryptedFx(t)
	if o := f.change(agentproto.NativeBitLockerSuspend, cp(func(p *agentproto.BitLockerChangeParams) { p.Reboots = 2 })); !o.OK || o.Data.Done != "suspended" {
		t.Fatalf("suspend: %+v", o)
	}
	if o := f.change(agentproto.NativeBitLockerResume, cp(nil)); !o.OK || o.Data.Done != "resumed" {
		t.Fatalf("resume: %+v", o)
	}
	if o := f.change(agentproto.NativeBitLockerDecrypt, cp(nil)); !o.OK || o.Data.Done != "decrypting" {
		t.Fatalf("decrypt: %+v", o)
	}
	if got := m.joined(); got != "protection:false:2,protection:true:0,decrypt" {
		t.Fatalf("calls: %s", got)
	}
}

func TestChangesRefuseBeforeTouchingAnything(t *testing.T) {
	boom := errors.New("boom")
	cases := map[string]struct {
		action string
		mut    func(*stubManager)
		p      agentproto.BitLockerChangeParams
		code   string
	}{
		"another computer":     {agentproto.NativeBitLockerSuspend, func(m *stubManager) { m.pre.Computer = "OTHER" }, cp(nil), "wrong_computer"},
		"too many restarts":    {agentproto.NativeBitLockerSuspend, func(*stubManager) {}, cp(func(p *agentproto.BitLockerChangeParams) { p.Reboots = 16 }), "bad_params"},
		"negative restarts":    {agentproto.NativeBitLockerSuspend, func(*stubManager) {}, cp(func(p *agentproto.BitLockerChangeParams) { p.Reboots = -1 }), "bad_params"},
		"not encrypted":        {agentproto.NativeBitLockerDecrypt, func(m *stubManager) { m.vol = &escrow.VolumeInfo{ID: mgrVol, Status: "decrypted"} }, cp(nil), "not_encrypted"},
		"no such volume":       {agentproto.NativeBitLockerResume, func(m *stubManager) { m.vol = nil }, cp(nil), "volume_not_found"},
		"already decrypting":   {agentproto.NativeBitLockerDecrypt, func(m *stubManager) { m.vol.Status = "decrypting" }, cp(nil), "already_decrypting"},
		"preconditions fail":   {agentproto.NativeBitLockerSuspend, func(m *stubManager) { m.preErr = boom }, cp(nil), "unsupported"},
		"windows refuses":      {agentproto.NativeBitLockerDecrypt, func(m *stubManager) { m.fail["decrypt"] = boom }, cp(nil), "change_failed"},
		"a bad mode":           {agentproto.NativeBitLockerRecovery, func(*stubManager) {}, cp(func(p *agentproto.BitLockerChangeParams) { p.Mode = "wipe" }), "bad_params"},
		"a bad target":         {agentproto.NativeBitLockerBackup, func(*stubManager) {}, cp(func(p *agentproto.BitLockerChangeParams) { p.Target = "dropbox" }), "bad_params"},
		"an unknown action":    {"bitlocker.format", func(*stubManager) {}, cp(nil), "bad_params"},
		"a volume that is not": {agentproto.NativeBitLockerSuspend, func(*stubManager) {}, agentproto.BitLockerChangeParams{Computer: computer, Volume: "C:\\x"}, "bad_params"},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			f, m := encryptedFx(t)
			c.mut(m)
			out := f.change(c.action, c.p)
			if out.OK || out.Error.Code != c.code {
				t.Fatalf("result %+v, want %s", out, c.code)
			}
			if c.code != "change_failed" && m.joined() != "" {
				t.Fatalf("the computer was changed: %s", m.joined())
			}
		})
	}
}

func TestBackupNeedsADomainOrEntraAndEveryPasswordGoes(t *testing.T) {
	f, m := encryptedFx(t)
	if o := f.change(agentproto.NativeBitLockerBackup, cp(func(p *agentproto.BitLockerChangeParams) { p.Target = "adds" })); o.OK || o.Error.Code != "not_joined" {
		t.Fatalf("not in a domain: %+v", o)
	}
	m.pre.DomainJoined = true
	m.vol.Protectors = []string{oldProt, "{OLD2}"}
	o := f.change(agentproto.NativeBitLockerBackup, cp(func(p *agentproto.BitLockerChangeParams) { p.Target = "adds" }))
	if !o.OK || o.Data.Count != 2 || m.joined() != "ad:{OLD1},ad:{OLD2}" {
		t.Fatalf("backup: %+v %s", o, m.joined())
	}
	if o := f.change(agentproto.NativeBitLockerBackup, cp(func(p *agentproto.BitLockerChangeParams) { p.Target = "entra" })); o.OK || o.Error.Code != "not_joined" {
		t.Fatalf("not in Entra: %+v", o)
	}
	m.pre.EntraJoined = true
	if o := f.change(agentproto.NativeBitLockerBackup, cp(func(p *agentproto.BitLockerChangeParams) { p.Target = "entra" })); !o.OK || !strings.HasSuffix(m.joined(), "entra:C::{OLD1},entra:C::{OLD2}") {
		t.Fatalf("entra: %+v %s", o, m.joined())
	}
	m.vol.Protectors = nil
	if o := f.change(agentproto.NativeBitLockerBackup, cp(func(p *agentproto.BitLockerChangeParams) { p.Target = "adds" })); o.OK || o.Error.Code != "no_recovery_password" {
		t.Fatalf("no password: %+v", o)
	}
	m.vol.Protectors = []string{oldProt}
	m.fail["backup"] = errors.New("boom")
	if o := f.change(agentproto.NativeBitLockerBackup, cp(func(p *agentproto.BitLockerChangeParams) { p.Target = "adds" })); o.OK || o.Error.Code != "backup_failed" {
		t.Fatalf("a failure: %+v", o)
	}
}

func TestRecoveryAddKeepsTheOldPasswordAndEscrowsTheNew(t *testing.T) {
	f, m := encryptedFx(t)
	out := f.change(agentproto.NativeBitLockerRecovery, cp(func(p *agentproto.BitLockerChangeParams) { p.Mode = "add" }))
	if !out.OK || out.Data.Done != "added" || out.Data.Escrow != "verified" {
		t.Fatalf("result: %+v", out)
	}
	if m.joined() != "add" {
		t.Fatalf("calls: %s (the old password must stay)", m.joined())
	}
	if len(f.server.records) != 1 || f.server.records[0].ProtectorID != newProt {
		t.Fatalf("records: %+v", f.server.records)
	}
	all := f.logs.String() + f.server.records[0].Enc + f.server.records[0].Ciphertext + f.server.records[0].Fingerprint
	if strings.Contains(all, newPass) || strings.Contains(all, strings.ReplaceAll(newPass, "-", "")) {
		t.Fatal("the password is in a log or a request")
	}
}

func TestRecoveryReplaceRemovesTheOldOnlyOnceTheNewIsVerified(t *testing.T) {
	f, m := encryptedFx(t)
	out := f.change(agentproto.NativeBitLockerRecovery, cp(func(p *agentproto.BitLockerChangeParams) { p.Mode = "replace" }))
	if !out.OK || out.Data.Done != "replaced" || out.Data.Count != 1 {
		t.Fatalf("result: %+v", out)
	}
	if m.joined() != "add,delete:{OLD1}" {
		t.Fatalf("order: %s", m.joined())
	}
	// A new password the server did not verify: the new one goes, the old stays.
	f2, m2 := encryptedFx(t)
	f2.server.answer = agentproto.EscrowAnswer{State: agentproto.EscrowStale}
	o := f2.change(agentproto.NativeBitLockerRecovery, cp(func(p *agentproto.BitLockerChangeParams) { p.Mode = "replace" }))
	if o.OK || o.Error.Code != "escrow_unverified" || m2.joined() != "add,delete:{NEW1}" {
		t.Fatalf("unverified: %+v %s", o, m2.joined())
	}
	// No escrow key from the server: nothing is added at all.
	f3, m3 := encryptedFx(t)
	f3.now = f3.now.Add(25 * time.Hour) // the key has expired
	if o := f3.change(agentproto.NativeBitLockerRecovery, cp(func(p *agentproto.BitLockerChangeParams) { p.Mode = "add" })); o.OK || m3.joined() != "" {
		t.Fatalf("no key: %+v %s", o, m3.joined())
	}
}
