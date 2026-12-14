//go:build integration

package keystore_test

import (
	"bytes"
	"context"
	"errors"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// ReadForJobTx runs in a transaction that already holds the audit chain's lock (an audit row appended earlier in it),
// as a winmod action's Prepare does: it finishes at once, the reveal is one row in that transaction, and a rollback
// takes it back with the job.
func TestReadForJobTxInATransactionHoldingTheAuditChain(t *testing.T) {
	s := newSetupFx(t, true)
	s.readyKeystore()
	secret := newKey(t, 2048)
	cred, err := s.storeKey(s.acme, keystore.KindSSHKey, "host key", secret)
	if err != nil {
		t.Fatal(err)
	}
	logger := audit.New(s.db, nil)
	sys := access.System("linuxssh")
	run := func(fail bool) ([]byte, error) {
		var got []byte
		ctx, cancel := context.WithTimeout(s.ctx, 10*time.Second)
		defer cancel()
		err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			if err := logger.Write(ctx, tx, audit.Event{Actor: audit.SystemActor("test"), Action: "device.change.open", Outcome: audit.Success}); err != nil {
				return err
			}
			j, err := s.svc.ReadForJobTx(ctx, tx, sys, cred.ID, []string{keystore.KindSSHKey}, "ssh_restore", nil)
			if err != nil {
				return err
			}
			got = append([]byte(nil), j.Secret...)
			j.Wipe()
			if fail {
				return errors.New("the job was refused later")
			}
			return nil
		})
		return got, err
	}
	start := time.Now()
	got, err := run(false)
	if err != nil || !bytes.Equal(got, secret) {
		t.Fatalf("reading in the caller's transaction: %v", err)
	}
	if d := time.Since(start); d > 5*time.Second {
		t.Errorf("took %s", d)
	}
	if n := s.audits(keystore.ActionCredentialReveal); n != "success:" {
		t.Errorf("reveal rows after a commit: %q", n)
	}
	if _, err := run(true); err == nil {
		t.Fatal("the refusal was lost")
	}
	if n := s.audits(keystore.ActionCredentialReveal); n != "success:" {
		t.Errorf("a rolled-back job left a reveal row: %q", n)
	}
	// The credential must be of a kind the job names.
	err = s.db.InTx(s.ctx, database.System, func(tx pgx.Tx) error {
		_, err := s.svc.ReadForJobTx(s.ctx, tx, sys, cred.ID, []string{keystore.KindCABackup}, "ssh_restore", nil)
		return err
	})
	if !errors.Is(err, keystore.ErrWrongKind) {
		t.Errorf("wrong kind: %v", err)
	}
}
