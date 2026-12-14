//go:build integration

package linuxssh

import (
	"context"
	"encoding/json"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// startRestore backs a host key up and starts a restore of it, under a deadline short enough that a self-deadlock
// on the audit chain fails the test within seconds instead of at the statement timeout.
func startRestore(t *testing.T, f *fx) (took time.Duration, err error) {
	t.Helper()
	dev := f.device(f.hq, "web1")
	k := f.sealed(t, "/etc/ssh/ssh_host_ed25519_key")
	if err := f.hook(f.event(t, ActHostKeyBackup, dev, `{}`, Sealed{Sealed: []SealedKey{k}})); err != nil {
		t.Fatal(err)
	}
	keyID := f.id(`SELECT id FROM ssh_keys WHERE device_id = $1`, dev)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	f.step.ok = true
	body := `{"opId":"` + uuid.NewString() + `","computer":"web1","keyId":"` + keyID.String() + `"}`
	ctx, cancel := context.WithTimeout(f.ctx, 8*time.Second)
	defer cancel()
	start := time.Now()
	_, err = f.jobs.RunWinmod(ctx, admin, jobs.WinmodInput{DeviceID: dev, Action: Name(ActHostKeyRestore), Params: json.RawMessage(body),
		Confirm: Name(ActHostKeyRestore) + ":web1"})
	return time.Since(start), err
}

// The restore's Prepare reads the key from the keystore inside the transaction that creates the job, and that
// transaction has already appended device.change.open, which holds the audit chain's lock. The read must be audited
// in that same transaction: a read in a transaction of its own waited for the lock until the statement timeout.
func TestRestoreReadsTheKeyInTheStartTransaction(t *testing.T) {
	f := newFx(t)
	took, err := startRestore(t, f)
	if err != nil {
		t.Fatalf("starting a restore: %v (after %s)", err, took)
	}
	if took > 5*time.Second {
		t.Errorf("starting a restore took %s", took)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = $1`, keystore.ActionCredentialReveal); n != 1 {
		t.Errorf("%d credential.reveal rows, want 1", n)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'device.change.open'`); n != 1 {
		t.Errorf("%d device.change.open rows, want 1", n)
	}
	if n := f.count(`SELECT count(*) FROM winmod_job_secrets`); n != 1 {
		t.Errorf("%d sealed secrets in the job, want 1", n)
	}
	if len(f.ks.reads) != 1 || !strings.HasPrefix(f.ks.reads[0], "ssh_restore:") {
		t.Errorf("reads: %v", f.ks.reads)
	}
}

// A restore that is refused leaves neither a reveal row nor a sealed secret behind.
func TestRestoreRefusedLeavesNoReveal(t *testing.T) {
	f := newFx(t)
	dev := f.device(f.hq, "web1")
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	f.step.ok = true
	body := `{"opId":"` + uuid.NewString() + `","computer":"web1","keyId":"` + uuid.NewString() + `"}`
	ctx, cancel := context.WithTimeout(f.ctx, 8*time.Second)
	defer cancel()
	if _, err := f.jobs.RunWinmod(ctx, admin, jobs.WinmodInput{DeviceID: dev, Action: Name(ActHostKeyRestore), Params: json.RawMessage(body),
		Confirm: Name(ActHostKeyRestore) + ":web1"}); err == nil {
		t.Fatal("a restore of an unknown key started")
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'credential.reveal'`) + f.count(`SELECT count(*) FROM winmod_job_secrets`); n != 0 {
		t.Errorf("%d rows left by a refused restore", n)
	}
}

// Other audited actions are not held up while a restore starts, nor after it.
func TestAuditWritesAreNotBlockedByRestore(t *testing.T) {
	f := newFx(t)
	logger := audit.New(f.db, time.Now)
	var wg sync.WaitGroup
	times := make(chan time.Duration, 40)
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := 0; j < 5; j++ {
				t0 := time.Now()
				ctx, cancel := context.WithTimeout(f.ctx, 8*time.Second)
				err := logger.Record(ctx, audit.Event{Actor: audit.SystemActor("test"), Action: "alert.suppress", Outcome: audit.Success, TargetType: "alert", TargetID: "x"})
				cancel()
				if err != nil {
					t.Errorf("an unrelated audit write failed: %v", err)
				}
				times <- time.Since(t0)
			}
		}()
	}
	took, err := startRestore(t, f)
	wg.Wait()
	close(times)
	if err != nil || took > 5*time.Second {
		t.Fatalf("starting a restore beside other audit writes: %v after %s", err, took)
	}
	for d := range times {
		if d > 3*time.Second {
			t.Errorf("an unrelated audit write took %s", d)
		}
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'alert.suppress'`); n != 40 {
		t.Errorf("%d suppress rows, want 40", n)
	}
}

// auditingKeys makes an organization's credential key the way the keystore does the first time: in a transaction of
// its own that appends to the audit chain.
type auditingKeys struct {
	f    *fx
	made map[uuid.UUID]bool
}

func (k *auditingKeys) CredentialKey(ctx context.Context, org uuid.UUID) (uuid.UUID, []byte, error) {
	if !k.made[org] {
		k.made[org] = true
		if err := audit.New(k.f.db, time.Now).Record(ctx, audit.Event{Actor: audit.SystemActor("keystore"), Action: keystore.ActionOrgKeyCreated,
			Outcome: audit.Success, OrganizationID: org, TargetType: "organization", TargetID: org.String()}); err != nil {
			return uuid.Nil, nil, err
		}
	}
	return uuid.New(), make([]byte, 32), nil
}

// A regenerate opens a change (which holds the chain) and seals a credential, so the first one of an organization
// would make the credential key inside that transaction: it is made before the transaction opens.
func TestRegenerateMakesTheOrgKeyBeforeTheStartTransaction(t *testing.T) {
	f := newFx(t)
	f.jobs.SetCredentialKeys(&auditingKeys{f: f, made: map[uuid.UUID]bool{}})
	dev := f.device(f.hq, "web1")
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	f.step.ok = true
	body := `{"opId":"` + uuid.NewString() + `","computer":"web1","path":"/etc/ssh/ssh_host_ed25519_key"}`
	ctx, cancel := context.WithTimeout(f.ctx, 8*time.Second)
	defer cancel()
	if _, err := f.jobs.RunWinmod(ctx, admin, jobs.WinmodInput{DeviceID: dev, Action: Name(ActHostKeyRegenerate), Params: json.RawMessage(body),
		Confirm: Name(ActHostKeyRegenerate) + ":web1"}); err != nil {
		t.Fatalf("starting a regenerate for an organization with no credential key: %v", err)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = $1`, keystore.ActionOrgKeyCreated); n != 1 {
		t.Errorf("%d org_key_created rows, want 1", n)
	}
}
