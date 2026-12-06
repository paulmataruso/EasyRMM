//go:build integration

package jobs

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// A winmod run that has been asked for, as the agent sees it.
type runFilesFixture struct {
	*fixture
	tech     access.Caller
	dev      uuid.UUID
	job, run uuid.UUID
}

func newRunFilesFixture(t *testing.T) *runFilesFixture {
	t.Helper()
	f := winmodFixture(t)
	r := &runFilesFixture{fixture: f}
	r.tech = f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	r.dev = f.winmodDevice("HQ-LNX", "linux")
	r.job, r.run = r.newRun(r.dev)
	return r
}

func (f *runFilesFixture) newRun(dev uuid.UUID) (job, run uuid.UUID) {
	f.t.Helper()
	w, err := f.svc.RunWinmod(f.ctx, f.tech, WinmodInput{DeviceID: dev, Action: "defender.test_read", Params: []byte(`{"name":"alice"}`)})
	if err != nil {
		e, _ := apperr.As(err)
		f.t.Fatalf("%v %v", err, e.Fields)
	}
	return w.JobID, w.RunID
}

// deliver gives the poll to the device, which makes its queued runs 'sent'.
func (f *runFilesFixture) deliver(dev uuid.UUID) {
	f.t.Helper()
	if _, err := f.svc.Poll(f.ctx, dev, []string{agentproto.CapJobParams}); err != nil {
		f.t.Fatal(err)
	}
}

func hashOf(b []byte) string {
	h := sha256.Sum256(b)
	return hex.EncodeToString(h[:])
}

// stage sends a file in chunks of 1 MiB as the agent does.
func (f *runFilesFixture) stage(dev, run uuid.UUID, name string, data []byte) error {
	return f.stageAs(dev, run, name, data, hashOf(data))
}

func (f *runFilesFixture) stageAs(dev, run uuid.UUID, name string, data []byte, sha string) error {
	total := (len(data) + agentproto.FileChunk - 1) / agentproto.FileChunk
	for i := 0; i < total; i++ {
		end := min((i+1)*agentproto.FileChunk, len(data))
		err := f.svc.StageFile(f.ctx, dev, run, FileUpload{Name: name, Index: i, Total: total, Size: int64(len(data)), SHA256: sha}, data[i*agentproto.FileChunk:end])
		if err != nil {
			return err
		}
	}
	return nil
}

func (f *runFilesFixture) storeInput(job, dev uuid.UUID, name string, data []byte) (agentproto.JobInput, error) {
	var in agentproto.JobInput
	err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		var err error
		in, err = f.svc.StoreJobInput(f.ctx, tx, JobInputOwner{Job: job, Organization: f.acme, Site: f.hq, Device: dev}, name, bytes.NewReader(data))
		return err
	})
	return in, err
}

func pattern(n int) []byte {
	b := make([]byte, n)
	for i := range b {
		b[i] = byte(i/agentproto.FileChunk*7 + i%251)
	}
	return b
}

func TestScriptRunHandsFilesBackWholeAndOnlyToItsReader(t *testing.T) {
	f := newRunFilesFixture(t)
	f.deliver(f.dev)
	data := pattern(3*agentproto.FileChunk + 99)
	if err := f.stage(f.dev, f.run, "ca-backup.zip", data); err != nil {
		t.Fatal(err)
	}
	files, err := f.svc.RunFiles(f.ctx, f.run)
	if err != nil || len(files) != 1 || !files[0].Ready || files[0].Size != int64(len(data)) || files[0].SHA256 != hashOf(data) {
		t.Fatalf("files %+v, %v", files, err)
	}
	r, info, err := f.svc.OpenRunFile(f.ctx, f.run, "ca-backup.zip")
	if err != nil {
		t.Fatal(err)
	}
	got, err := io.ReadAll(r)
	_ = r.Close()
	if err != nil || !bytes.Equal(got, data) || info.SHA256 != hashOf(data) {
		t.Fatalf("read back %d bytes of %d: %v", len(got), len(data), err)
	}
	// A chunk sent again after the file is complete changes nothing.
	if err := f.stage(f.dev, f.run, "ca-backup.zip", data); err != nil {
		t.Errorf("a repeated upload: %v", err)
	}
	if n := f.count(`SELECT count(*) FROM job_run_file_chunks`); n != 4 {
		t.Errorf("%d chunks kept", n)
	}
	if err := f.svc.DeleteRunFiles(f.ctx, f.run); err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM job_run_files`) + f.count(`SELECT count(*) FROM job_run_file_chunks`); n != 0 {
		t.Errorf("%d rows left after delete", n)
	}
	if _, _, err := f.svc.OpenRunFile(f.ctx, f.run, "ca-backup.zip"); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a deleted file opened: %v", err)
	}
}

func TestScriptRunFileThatArrivesChangedIsRefusedAndItsChunksGo(t *testing.T) {
	f := newRunFilesFixture(t)
	f.deliver(f.dev)
	data := pattern(2*agentproto.FileChunk + 5)
	if err := f.stageAs(f.dev, f.run, "x.zip", data, hashOf([]byte("something else"))); err != nil {
		t.Fatal(err)
	}
	files, _ := f.svc.RunFiles(f.ctx, f.run)
	if len(files) != 1 || files[0].Ready || files[0].Reason == "" {
		t.Fatalf("files %+v", files)
	}
	if _, _, err := f.svc.OpenRunFile(f.ctx, f.run, "x.zip"); err == nil {
		t.Error("a refused file opened")
	}
	if n := f.count(`SELECT count(*) FROM job_run_file_chunks`); n != 0 {
		t.Errorf("%d chunks of a refused file kept", n)
	}
}

func TestScriptRunFilesAreHeldToTheRunItsDeviceAndTheLimits(t *testing.T) {
	f := newRunFilesFixture(t)
	other := f.winmodDevice("HQ-OTHER", "linux")
	f.deliver(f.dev)
	small := []byte("data")
	// Not this device's run.
	if err := f.stage(other, f.run, "a.zip", small); !errors.Is(err, ErrRunNotFound) {
		t.Errorf("another device's upload: %v", err)
	}
	// A run that is not open (here, one still queued) takes no file.
	_, queued := f.newRun(other)
	if err := f.stage(other, queued, "a.zip", small); err == nil {
		t.Error("a file for a run that was not delivered")
	}
	// Only winmod runs hand files back: a plain script job does not.
	super := f.user("root@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	sc, err := f.svc.CreateScript(f.ctx, super, ScriptInput{Name: "plain", Shell: "sh", Body: "true"})
	if err != nil {
		t.Fatal(err)
	}
	j, err := f.svc.CreateJob(f.ctx, super, JobInput{ScriptID: sc.ID, DeviceIDs: []uuid.UUID{f.dev}})
	if err != nil {
		t.Fatal(err)
	}
	f.deliver(f.dev)
	if err := f.stage(f.dev, j.Runs[0].ID, "a.zip", small); err == nil {
		t.Error("a file for a run that is not a module's")
	}
	for i := 0; i < MaxRunOutputFiles; i++ {
		if err := f.stage(f.dev, f.run, "f"+string(rune('a'+i))+".zip", small); err != nil {
			t.Fatal(err)
		}
	}
	if err := f.stage(f.dev, f.run, "one-more.zip", small); err == nil {
		t.Error("a ninth file was kept")
	}
	// Bad names and the storage limit.
	if err := f.stage(f.dev, f.run, "../etc", small); err == nil {
		t.Error("a path as a name")
	}
	f.exec(`INSERT INTO settings (key, value) VALUES ($1, to_jsonb($2::bigint)) ON CONFLICT (key) DO UPDATE SET value = excluded.value`, FilesLimitSetting, int64(8))
	if err := f.stage(f.dev, f.run, "full.zip", small); err == nil {
		t.Error("a file kept in a full store")
	}
}

func TestInputsReachOnlyTheRunOfTheirJobWhileItIsOpenAndAreHashChecked(t *testing.T) {
	f := newRunFilesFixture(t)
	other := f.winmodDevice("HQ-OTHER", "linux")
	data := pattern(agentproto.MaxFileUploadBytes) // 64 MiB, the largest
	in, err := f.storeInput(f.job, f.dev, "ca.zip", data)
	if err != nil {
		t.Fatal(err)
	}
	if in.Size != int64(len(data)) || in.SHA256 != hashOf(data) {
		t.Fatalf("input %+v", in)
	}
	if _, err := f.svc.InputChunk(f.ctx, f.dev, f.run, "ca.zip", 0); !errors.Is(err, ErrRunNotFound) {
		t.Errorf("before delivery: %v", err)
	}
	f.deliver(f.dev)
	var whole []byte
	for i := 0; i < 64; i++ {
		b, err := f.svc.InputChunk(f.ctx, f.dev, f.run, "ca.zip", i)
		if err != nil {
			t.Fatalf("chunk %d: %v", i, err)
		}
		whole = append(whole, b...)
	}
	if !bytes.Equal(whole, data) {
		t.Error("the chunks do not make the input")
	}
	if _, err := f.svc.InputChunk(f.ctx, f.dev, f.run, "ca.zip", 64); err == nil {
		t.Error("a chunk past the end")
	}
	// Another device, another run, another name, a bad index: nothing.
	_, otherRun := f.newRun(other)
	f.deliver(other)
	for name, get := range map[string]func() ([]byte, error){
		"other device": func() ([]byte, error) { return f.svc.InputChunk(f.ctx, other, f.run, "ca.zip", 0) },
		"other run":    func() ([]byte, error) { return f.svc.InputChunk(f.ctx, other, otherRun, "ca.zip", 0) },
		"other name":   func() ([]byte, error) { return f.svc.InputChunk(f.ctx, f.dev, f.run, "x.zip", 0) },
		"path name":    func() ([]byte, error) { return f.svc.InputChunk(f.ctx, f.dev, f.run, "../ca.zip", 0) },
		"negative":     func() ([]byte, error) { return f.svc.InputChunk(f.ctx, f.dev, f.run, "ca.zip", -1) },
		"unknown run":  func() ([]byte, error) { return f.svc.InputChunk(f.ctx, f.dev, uuid.New(), "ca.zip", 0) },
	} {
		b, err := get()
		if err == nil || len(b) != 0 {
			t.Errorf("%s: served %d bytes, err %v", name, len(b), err)
		}
	}
	// The signed job names it; when the run is over it is gone.
	var named []agentproto.JobInput
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		var err error
		named, err = f.svc.JobInputs(f.ctx, tx, f.job)
		return err
	}); err != nil || len(named) != 1 || named[0] != in {
		t.Errorf("job inputs %+v, %v", named, err)
	}
	f.exec(`UPDATE job_runs SET status = 'succeeded', finished_at = now() WHERE id = $1`, f.run)
	if _, err := f.svc.InputChunk(f.ctx, f.dev, f.run, "ca.zip", 0); !errors.Is(err, ErrRunNotFound) {
		t.Errorf("after the run ended: %v", err)
	}
	if err := f.svc.DeleteJobInputs(f.ctx, f.job); err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM job_run_files`) + f.count(`SELECT count(*) FROM job_run_file_chunks`); n != 0 {
		t.Errorf("%d rows left", n)
	}
}

func TestInputsRefuseWhatIsEmptyTooLargeOrNotStorable(t *testing.T) {
	f := newRunFilesFixture(t)
	for name, c := range map[string]struct {
		file string
		data []byte
	}{
		"empty":     {"a.bin", nil},
		"too large": {"b.bin", make([]byte, agentproto.MaxFileUploadBytes+1)},
		"bad name":  {".hidden", []byte("x")},
	} {
		if _, err := f.storeInput(f.job, f.dev, c.file, c.data); err == nil {
			t.Errorf("%s: stored", name)
		}
	}
	// A failed store leaves nothing (the caller's transaction rolls back).
	if n := f.count(`SELECT count(*) FROM job_run_files`); n != 0 {
		t.Errorf("%d rows after refused inputs", n)
	}
	f.exec(`INSERT INTO settings (key, value) VALUES ($1, to_jsonb($2::bigint)) ON CONFLICT (key) DO UPDATE SET value = excluded.value`, FilesLimitSetting, int64(8))
	if _, err := f.storeInput(f.job, f.dev, "c.bin", []byte("more than eight bytes")); err == nil {
		t.Error("an input stored in a full store")
	}
}

func TestExpiredScriptFilesAreRemovedByTheSweep(t *testing.T) {
	f := newRunFilesFixture(t)
	f.deliver(f.dev)
	if err := f.stage(f.dev, f.run, "a.zip", []byte("data")); err != nil {
		t.Fatal(err)
	}
	if _, err := f.storeInput(f.job, f.dev, "in.bin", []byte("input")); err != nil {
		t.Fatal(err)
	}
	f.asOwner(`UPDATE job_run_files SET expires_at = now() - interval '1 minute'`)
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		n, err := f.svc.purgeFiles(f.ctx, tx)
		if n != 2 {
			t.Errorf("purged %d", n)
		}
		return err
	}); err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM job_run_file_chunks`); n != 0 {
		t.Errorf("%d chunks left", n)
	}
}
