package linuxssh

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/changes"
)

// The contract between the agent, the server and the console (ADR-0102). testdata/sshcontract at the repository root
// holds what the agent printed on a real Linux computer (one file per action: the data of its result line) and what
// the console sends (console_requests.json). The agent's tests and the console's tests read the same files, so a shape
// that one side changes and the others do not fails a test on the side that changed it.

const contractDir = "../../../../testdata/sshcontract"

func fixture(t *testing.T, name string) json.RawMessage {
	t.Helper()
	b, err := os.ReadFile(filepath.Join(contractDir, name+".json"))
	if err != nil {
		t.Fatalf("fixture %s: %v", name, err)
	}
	return b
}

// Every answer the agent printed is a valid result of its action: the server's decode (strict, as in production)
// accepts it.
func TestAgentAnswersAreValidResults(t *testing.T) {
	c := catalog(t)
	for _, name := range []string{ActStatus, ActUsers, ActSessions, ActConfigPreview, ActConfigApply, ActHostKeyBackup, ActUserKeyGenerate, ActUserKeyBackup} {
		a, ok := c.Lookup(Name(name))
		if !ok {
			t.Fatalf("%s is not in the catalog", name)
		}
		if _, err := a.Decode(fixture(t, name)); err != nil {
			t.Errorf("%s: the agent's answer is not a valid result: %v", name, err)
		}
	}
}

// Sealed keys: what the agent sealed passes the checks the result hook makes before it stores a credential. (rc.39
// failed here with a 500: the agent named a key's type "ssh-ed25519".)
func TestSealedKeysOfTheAgentAreStorable(t *testing.T) {
	for name, kind := range map[string]string{ActHostKeyBackup: "host", ActUserKeyGenerate: "user", ActUserKeyBackup: "user"} {
		var res struct {
			User   string      `json:"user"`
			Sealed []SealedKey `json:"sealed"`
		}
		if err := json.Unmarshal(fixture(t, name), &res); err != nil {
			t.Fatal(err)
		}
		if len(res.Sealed) == 0 {
			t.Fatalf("%s: nothing sealed", name)
		}
		for _, k := range res.Sealed {
			k.LinuxUser = res.User
			if _, _, _, err := checkSealed(k, kind); err != nil {
				t.Errorf("%s: %v", name, err)
			}
		}
	}
}

// The stored form of a result drops the sealed bytes and keeps the rest.
func TestSealedBytesAreNotKept(t *testing.T) {
	c := catalog(t)
	for _, name := range []string{ActHostKeyBackup, ActUserKeyGenerate, ActUserKeyBackup} {
		a, _ := c.Lookup(Name(name))
		out, err := a.Decode(fixture(t, name))
		if err != nil {
			t.Fatal(err)
		}
		var res struct {
			Sealed []SealedKey `json:"sealed"`
		}
		if err := json.Unmarshal(out, &res); err != nil || len(res.Sealed) == 0 {
			t.Fatalf("%s: %v", name, err)
		}
		for _, k := range res.Sealed {
			if k.Enc != "" || k.CT != "" || k.Fingerprint == "" {
				t.Errorf("%s: a stored sealed key must lose its bytes and keep its fingerprint", name)
			}
		}
	}
}

// A keep, a revert and a status read of a change are read by the server as a ChangeRecord with a state it knows.
func TestChangeRecordsAreUnderstood(t *testing.T) {
	known := []string{changes.HostArmed, changes.HostKept, changes.HostReverting, changes.HostReverted, changes.HostAlreadyReverted,
		changes.HostRevertFailed, changes.HostRefused, changes.HostUnknown}
	for _, name := range []string{"change_keep", "change_status"} {
		var rec ChangeRecord
		if err := json.Unmarshal(fixture(t, name), &rec); err != nil {
			t.Fatal(err)
		}
		if !slices.Contains(known, rec.State) || rec.OpID == "" {
			t.Errorf("%s: %+v", name, rec)
		}
		if rec.Deadline != "" {
			if _, err := parseTime(rec.Deadline); err != nil {
				t.Errorf("%s: the deadline %q is not a time the server reads", name, rec.Deadline)
			}
		}
	}
	var applied Applied
	if err := json.Unmarshal(fixture(t, ActConfigApply), &applied); err != nil {
		t.Fatal(err)
	}
	if _, err := parseTime(applied.Change.Deadline); err != nil || applied.Change.State != changes.HostArmed {
		t.Errorf("an apply must report an armed change with a deadline: %+v", applied.Change)
	}
}

type consoleRequest struct {
	Action  string          `json:"action"`
	Params  json.RawMessage `json:"params"`
	Confirm string          `json:"confirm"`
	// Refused names a request the console must not send any more; the catalog has to refuse it.
	Refused bool `json:"refused"`
}

// Every request the console sends is valid for the catalog: its parameters pass the action's checks, and its typed
// confirmation is the one the action asks for.
func TestConsoleRequestsAreValid(t *testing.T) {
	var reqs []consoleRequest
	if err := json.Unmarshal(fixture(t, "console_requests"), &reqs); err != nil {
		t.Fatal(err)
	}
	c := catalog(t)
	seen := map[string]bool{}
	for _, r := range reqs {
		a, ok := c.Lookup(Name(r.Action))
		if !ok {
			t.Errorf("%s: the console sends an action the catalog does not have", r.Action)
			continue
		}
		chk, err := a.Validate(r.Params)
		if r.Refused {
			if err == nil {
				t.Errorf("%s: %s is refused by the console's rules, the catalog accepted it", r.Action, r.Params)
			}
			continue
		}
		seen[r.Action] = true
		if err != nil {
			t.Errorf("%s: the catalog refuses what the console sends (%s): %v", r.Action, r.Params, err)
			continue
		}
		if a.NeedsConfirm() && !strings.HasSuffix(a.ConfirmText(chk.Subject), ":"+r.Confirm) {
			t.Errorf("%s: the console confirms with %q, the action asks for %q", r.Action, r.Confirm, a.ConfirmText(chk.Subject))
		}
	}
	// Every action the console can start is covered.
	for _, name := range []string{ActConfigPreview, ActConfigApply, ActServiceRestart, ActAuthKeyAdd, ActAuthKeyRemove, ActHostKeyBackup,
		ActHostKeyRegenerate, ActHostKeyRestore, ActUserKeyGenerate, ActUserKeyBackup, ActUserKeyRestore} {
		if !seen[name] {
			t.Errorf("console_requests.json has no request for %s", name)
		}
	}
}
