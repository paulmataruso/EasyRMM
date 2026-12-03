package host

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/updater/internal/release"
)

const (
	testRequestID  = "0b3f2c7a-5d1e-4c8a-9b6f-1a2b3c4d5e6f"
	testRequestID2 = "1b3f2c7a-5d1e-4c8a-9b6f-1a2b3c4d5e6f"
	testRequestID3 = "2b3f2c7a-5d1e-4c8a-9b6f-1a2b3c4d5e6f"
)

// engineHost is a test host with a statements key in .env and a key ring.
func engineHost(t *testing.T) (*testHost, string, string) {
	t.Helper()
	h := newTestHost(t, "v1.0.0", release.ChannelStable)
	env := filepath.Join(h.u.Config.Deployment, ".env")
	old, err := os.ReadFile(env)
	if err != nil {
		t.Fatal(err)
	}
	writeFile(t, env, string(old)+"EASYRMM_PATCHING_KEY=oldoldoldoldoldoldoldoldoldoldoldoldoldold1\n", 0o600)
	ring := filepath.Join(h.dataRoot, "easypatch", "keys")
	if err := os.MkdirAll(ring, 0o700); err != nil {
		t.Fatal(err)
	}
	writeFile(t, filepath.Join(ring, "key-1.xml"), "the old ring", 0o600)
	return h, env, ring
}

func readEngineStatus(t *testing.T, h *testHost) engineStatus {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(h.dataRoot, "updater", "status", engineRecordFile))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(b), "keys.replaced") || strings.Contains(string(b), "envCopy") {
		t.Errorf("the status shows the updater's paths: %s", b)
	}
	var st engineStatus
	if err := json.Unmarshal(b, &st); err != nil {
		t.Fatal(err)
	}
	return st
}

func ask(h *testHost, id, op string, statements, ring bool) error {
	return h.u.ReplaceEngineCredentials(context.Background(), EngineRequest{ID: id, Op: op, Statements: statements, KeyRing: ring, By: "tester"})
}

func TestEngineCredentialsReplaceAndFinish(t *testing.T) {
	h, env, ring := engineHost(t)
	if err := ask(h, testRequestID, EngineReplace, true, true); err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(env)
	if strings.Contains(string(b), "oldold") || len(envValue(b, "EASYRMM_PATCHING_KEY")) != 44 || envValue(b, "EASYRMM_SECRET_KEY") != "secret" {
		t.Errorf(".env after the replacement: %s", b)
	}
	if es, _ := os.ReadDir(ring); len(es) != 0 {
		t.Errorf("the new ring is not empty: %v", es)
	}
	if fi, err := os.Stat(ring); err != nil || fi.Mode().Perm() != 0o700 {
		t.Errorf("the new ring: %v, %v", fi, err)
	}
	st := readEngineStatus(t, h)
	if st.Result != EngineReplaced || !st.Kept || !st.Statements || !st.KeyRing || st.Ended == nil || st.By != "tester" {
		t.Errorf("status %+v", st)
	}
	var recreated bool
	for _, c := range h.docker.calls {
		if strings.Contains(c, "--force-recreate") && strings.Contains(c, "server easypatch-api easypatch-worker") {
			recreated = true
		}
	}
	if !recreated {
		t.Errorf("the three services were not recreated: %v", h.docker.calls)
	}
	// Another replacement waits for this one to be finished or rolled back.
	if err := ask(h, testRequestID2, EngineReplace, true, false); err == nil || !strings.Contains(err.Error(), "not finished") {
		t.Errorf("a second replacement: %v", err)
	}
	if err := ask(h, testRequestID2, EngineFinish, false, false); err != nil {
		t.Fatal(err)
	}
	st = readEngineStatus(t, h)
	if st.Result != EngineFinished || st.Kept {
		t.Errorf("status after finish %+v", st)
	}
	left, _ := filepath.Glob(filepath.Join(h.dataRoot, "easypatch", "keys.replaced-*"))
	copies, _ := filepath.Glob(filepath.Join(h.u.StateDir, engineSavedDir, "env.*"))
	if len(left)+len(copies) != 0 {
		t.Errorf("the old credentials are still there: %v %v", left, copies)
	}
	if err := ask(h, testRequestID3, EngineFinish, false, false); err == nil {
		t.Error("finished twice")
	}
	if err := ask(h, testRequestID3, EngineRollback, false, false); err == nil {
		t.Error("rolled back after finish")
	}
}

func TestEngineCredentialsRollBack(t *testing.T) {
	h, env, ring := engineHost(t)
	before, _ := os.ReadFile(env)
	if err := ask(h, testRequestID, EngineReplace, true, true); err != nil {
		t.Fatal(err)
	}
	if err := ask(h, testRequestID2, EngineRollback, false, false); err != nil {
		t.Fatal(err)
	}
	after, _ := os.ReadFile(env)
	if string(after) != string(before) {
		t.Errorf(".env is not as it was:\n%s\n%s", before, after)
	}
	if b, err := os.ReadFile(filepath.Join(ring, "key-1.xml")); err != nil || string(b) != "the old ring" {
		t.Errorf("the old ring is not back: %q %v", b, err)
	}
	if st := readEngineStatus(t, h); st.Result != EngineRolledBack || st.Kept {
		t.Errorf("status %+v", st)
	}
}

func TestEngineCredentialsFailurePutsTheOldOnesBack(t *testing.T) {
	h, env, ring := engineHost(t)
	before, _ := os.ReadFile(env)
	calls := 0
	h.docker.fail = func(_ string, args []string) error {
		if strings.Contains(strings.Join(args, " "), "--force-recreate") {
			calls++
			if calls == 1 {
				return errors.New("the engine is not healthy")
			}
		}
		return nil
	}
	err := ask(h, testRequestID, EngineReplace, true, true)
	if err == nil || !strings.Contains(err.Error(), "not healthy") {
		t.Fatalf("error %v", err)
	}
	after, _ := os.ReadFile(env)
	if string(after) != string(before) {
		t.Errorf(".env is not as it was: %s", after)
	}
	if b, err := os.ReadFile(filepath.Join(ring, "key-1.xml")); err != nil || string(b) != "the old ring" {
		t.Errorf("the old ring is not back: %q %v", b, err)
	}
	if calls != 2 {
		t.Errorf("recreated %d times, want 2 (the new, then the old)", calls)
	}
	st := readEngineStatus(t, h)
	if st.Result != EngineFailed || st.Kept || !strings.Contains(st.Reason, "old credentials are back") {
		t.Errorf("status %+v", st)
	}
	// Nothing is waiting, so a new replacement is allowed.
	h.docker.fail = nil
	if err := ask(h, testRequestID2, EngineReplace, false, true); err != nil {
		t.Errorf("after a failure: %v", err)
	}
}

func TestEngineCredentialsFailureWhenTheOldOnesCannotComeBack(t *testing.T) {
	h, _, _ := engineHost(t)
	h.docker.fail = func(_ string, args []string) error {
		if strings.Contains(strings.Join(args, " "), "--force-recreate") {
			return errors.New("docker is gone")
		}
		return nil
	}
	if err := ask(h, testRequestID, EngineReplace, true, true); err == nil {
		t.Fatal("no error")
	}
	st := readEngineStatus(t, h)
	if st.Result != EngineFailed || !st.Kept || !strings.Contains(st.Reason, "putting the old credentials back failed") {
		t.Errorf("status %+v", st)
	}
	// What was kept can still be put back.
	h.docker.fail = nil
	if err := ask(h, testRequestID2, EngineRollback, false, false); err != nil {
		t.Errorf("rollback after the failed restore: %v", err)
	}
}

func TestEngineCredentialsCutShortRunIsPutBack(t *testing.T) {
	h, env, ring := engineHost(t)
	before, _ := os.ReadFile(env)
	// A replacement that was killed after moving the ring and writing .env.
	_, aside, envCopy := h.u.enginePaths(&deployment{dataRoot: h.dataRoot}, testRequestID)
	if err := os.MkdirAll(filepath.Dir(envCopy), 0o700); err != nil {
		t.Fatal(err)
	}
	writeFile(t, envCopy, string(before), 0o600)
	if err := os.Rename(ring, aside); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(ring, 0o700); err != nil {
		t.Fatal(err)
	}
	writeFile(t, env, "EASYRMM_DATA_ROOT="+h.dataRoot+"\nEASYRMM_PATCHING_KEY=newnewnewnewnewnewnewnewnewnewnewnewnewne\n", 0o600)
	d := &deployment{dir: h.u.Config.Deployment, dataRoot: h.dataRoot}
	rec := &EngineCredentials{ID: testRequestID, Op: EngineReplace, Statements: true, KeyRing: true, Result: EngineRunning, Kept: true, EnvCopy: envCopy, OldRing: aside}
	if err := h.u.saveEngine(d, rec); err != nil {
		t.Fatal(err)
	}
	if err := ask(h, testRequestID2, EngineFinish, false, false); err == nil || !strings.Contains(err.Error(), "no replacement") {
		t.Fatalf("finish after a cut short run: %v", err)
	}
	after, _ := os.ReadFile(env)
	if string(after) != string(before) {
		t.Errorf(".env was not put back: %s", after)
	}
	if b, _ := os.ReadFile(filepath.Join(ring, "key-1.xml")); string(b) != "the old ring" {
		t.Errorf("the ring was not put back")
	}
	if st := readEngineStatus(t, h); st.Result != EngineFailed || !strings.Contains(st.Reason, "cut short") {
		t.Errorf("status %+v", st)
	}
}

func TestEngineCredentialsKeyRingAloneAndNoRing(t *testing.T) {
	h, env, ring := engineHost(t)
	before, _ := os.ReadFile(env)
	if err := ask(h, testRequestID, EngineReplace, false, true); err != nil {
		t.Fatal(err)
	}
	after, _ := os.ReadFile(env)
	if string(after) != string(before) {
		t.Error("the key ring alone changed .env")
	}
	if err := ask(h, testRequestID2, EngineRollback, false, false); err != nil {
		t.Fatal(err)
	}
	// An engine that has made no ring yet: nothing to move, and a rollback
	// leaves nothing behind either.
	if err := os.RemoveAll(ring); err != nil {
		t.Fatal(err)
	}
	if err := ask(h, testRequestID3, EngineReplace, true, true); err != nil {
		t.Fatal(err)
	}
	if err := ask(h, "3b3f2c7a-5d1e-4c8a-9b6f-1a2b3c4d5e6f", EngineRollback, false, false); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(ring); !os.IsNotExist(err) {
		t.Errorf("a ring appeared: %v", err)
	}
}

func TestEngineRequestCheck(t *testing.T) {
	for _, tc := range []struct {
		name string
		req  EngineRequest
		want string
	}{
		{"id", EngineRequest{ID: "../x", Op: EngineFinish}, "no valid id"},
		{"op", EngineRequest{ID: testRequestID, Op: "upgrade"}, "not replace"},
		{"nothing named", EngineRequest{ID: testRequestID, Op: EngineReplace}, "neither"},
		{"author", EngineRequest{ID: testRequestID, Op: EngineFinish, By: "a\nb"}, "not a name"},
	} {
		if err := tc.req.Check(); err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%s: %v", tc.name, err)
		}
	}
	if err := (EngineRequest{ID: testRequestID, Op: EngineReplace, Statements: true}).Check(); err != nil {
		t.Error(err)
	}
	h, _, _ := engineHost(t)
	if err := ask(h, testRequestID, "nonsense", false, false); err == nil {
		t.Error("a bad request was carried out")
	}
	if err := ask(h, testRequestID, EngineRollback, false, false); err == nil {
		t.Error("rolled back with nothing to roll back")
	}
}

func TestProcessRequests(t *testing.T) {
	h, env, _ := engineHost(t)
	dir := filepath.Join(h.dataRoot, "updater", "requests")
	if err := h.u.ProcessRequests(context.Background()); err != nil {
		t.Fatalf("no requests directory: %v", err)
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	good, _ := json.Marshal(EngineRequest{ID: testRequestID, Action: EngineAction, Op: EngineReplace, Statements: true, By: "alice"})
	writeFile(t, filepath.Join(dir, "good.json"), string(good), 0o644)
	writeFile(t, filepath.Join(dir, "upgrade.json"), `{"action":"upgrade","id":"x"}`, 0o644)
	writeFile(t, filepath.Join(dir, "huge.json"), `{"action":"engine-credentials","pad":"`+strings.Repeat("a", 2000)+`"}`, 0o644)
	writeFile(t, filepath.Join(dir, "notjson.json"), `{`, 0o644)
	writeFile(t, filepath.Join(dir, "other.txt"), `x`, 0o644)
	writeFile(t, filepath.Join(dir, "being-written.json.abc.tmp"), `{`, 0o644)
	outside := filepath.Join(t.TempDir(), "outside.json")
	writeFile(t, outside, string(good), 0o644)
	if err := os.Symlink(outside, filepath.Join(dir, "link.json")); err != nil {
		t.Fatal(err)
	}
	err := h.u.ProcessRequests(context.Background())
	if err == nil {
		t.Error("the request that is not JSON gave no error")
	}
	es, _ := os.ReadDir(dir)
	if len(es) != 1 || es[0].Name() != "being-written.json.abc.tmp" {
		t.Errorf("the directory holds %v: only the file being written stays", es)
	}
	if _, err := os.Stat(outside); err != nil {
		t.Errorf("the link's target was removed: %v", err)
	}
	b, _ := os.ReadFile(env)
	if strings.Contains(string(b), "oldold") {
		t.Errorf("the good request was not carried out: %s", b)
	}
	// A refused request (nothing to finish) is reported and removed too.
	bad, _ := json.Marshal(EngineRequest{ID: testRequestID2, Action: EngineAction, Op: EngineRollback, By: "alice"})
	if err := os.Remove(filepath.Join(dir, "being-written.json.abc.tmp")); err != nil {
		t.Fatal(err)
	}
	writeFile(t, filepath.Join(dir, "bad.json"), string(bad), 0o644)
	if err := h.u.ProcessRequests(context.Background()); err != nil {
		// rollback is allowed: the replacement above is waiting
		t.Errorf("rollback request: %v", err)
	}
}

func TestReplaceFromInstallsTheRequestUnits(t *testing.T) {
	dir := t.TempDir()
	deploy := filepath.Join(dir, "deploy")
	writeFile(t, filepath.Join(deploy, "updater", "easyrmm-updater-linux-"+runtime.GOARCH), "bin", 0o755)
	for _, u := range unitFiles {
		writeFile(t, filepath.Join(deploy, "updater", u), "unit", 0o644)
	}
	writeFile(t, filepath.Join(deploy, "updater", requestsServiceUnit), "[Service]\n", 0o644)
	writeFile(t, filepath.Join(deploy, "updater", requestsPathUnit), "[Path]\nDirectoryNotEmpty=@DATA_ROOT@/updater/requests\n", 0o644)
	writeFile(t, filepath.Join(deploy, ".env"), "EASYRMM_DATA_ROOT=/data/easy\n", 0o600)
	units := filepath.Join(dir, "units")
	if err := os.MkdirAll(units, 0o755); err != nil {
		t.Fatal(err)
	}
	var ran []string
	in := Install{Binary: filepath.Join(dir, "updater"), UnitDir: units, Systemctl: func(_ context.Context, args ...string) error {
		ran = append(ran, strings.Join(args, " "))
		return nil
	}}
	if err := in.replaceFrom(context.Background(), deploy); err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(filepath.Join(units, requestsPathUnit))
	if err != nil || !strings.Contains(string(b), "DirectoryNotEmpty=/data/easy/updater/requests") {
		t.Errorf("the path unit: %q, %v", b, err)
	}
	if !slices.Contains(ran, "enable --now "+requestsPathUnit) {
		t.Errorf("systemctl ran %v", ran)
	}
	// A bundle from before the units installs none.
	if err := os.Remove(filepath.Join(deploy, "updater", requestsServiceUnit)); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(units, requestsPathUnit)); err != nil {
		t.Fatal(err)
	}
	if err := in.replaceFrom(context.Background(), deploy); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(units, requestsPathUnit)); !os.IsNotExist(err) {
		t.Errorf("a path unit from a bundle without one: %v", err)
	}
	// A data root that is not a clean path is refused.
	writeFile(t, filepath.Join(deploy, "updater", requestsServiceUnit), "[Service]\n", 0o644)
	writeFile(t, filepath.Join(deploy, ".env"), "EASYRMM_DATA_ROOT=/data/../etc\n", 0o600)
	if err := in.replaceFrom(context.Background(), deploy); err == nil {
		t.Error("an unclean data root was accepted")
	}
}
