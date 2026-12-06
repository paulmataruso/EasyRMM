package hyperv

import (
	"encoding/json"
	"testing"
)

func TestVersionAtLeast(t *testing.T) {
	for _, tc := range []struct {
		have, min string
		want      bool
	}{
		{"1.0.0-rc.21", "1.0.0-rc.21", true},
		{"1.0.0-rc.22", "1.0.0-rc.21", true},
		{"1.0.0-rc.20", "1.0.0-rc.21", false},
		{"1.0.0-rc.9", "1.0.0-rc.21", false},
		{"1.0.0-rc.100", "1.0.0-rc.21", true},
		{"1.0.0", "1.0.0-rc.21", true},
		{"1.0.1", "1.0.0-rc.21", true},
		{"0.9.9", "1.0.0-rc.21", false},
		{"1.0.0-rc.21", "1.0.0", false},
		{"v1.0.0-rc.21+build5", "1.0.0-rc.21", true},
		{"", "1.0.0-rc.21", false},
		{"dev", "1.0.0-rc.21", false},
		{"1.0", "1.0.0-rc.21", false},
	} {
		if got := versionAtLeast(tc.have, tc.min); got != tc.want {
			t.Errorf("versionAtLeast(%q, %q) = %v", tc.have, tc.min, got)
		}
	}
}

func TestEntryStatesMapToRecordStates(t *testing.T) {
	adopted := &Record{Adopted: true}
	for entry, want := range map[string]string{
		"starting": StateRunning, "running": StateRunning, "interrupted": StateInterrupted, "succeeded": StateSucceeded,
		"failed": StateFailed, "canceled": StateCanceled, "rolled_back": StateRolledBack, "abandoned": StateAbandoned, "nonsense": "",
	} {
		if got := mapped(&Record{}, entry); got != want {
			t.Errorf("%s: %q, want %q", entry, got, want)
		}
	}
	// An adopted record stays adopted while the host's entry is open, and follows it when it ends.
	for entry, want := range map[string]string{"running": StateAdopted, "interrupted": StateAdopted, "succeeded": StateSucceeded, "failed": StateFailed} {
		if got := mapped(adopted, entry); got != want {
			t.Errorf("adopted, %s: %q, want %q", entry, got, want)
		}
	}
}

func TestOpenStates(t *testing.T) {
	open := map[string]bool{StateRecorded: true, StateSent: true, StateRunning: true, StateInterrupted: true, StateAdopted: true, StateUnknown: true}
	for _, s := range []string{StateRecorded, StateSent, StateRunning, StateSucceeded, StateFailed, StateCanceled, StateInterrupted, StateRolledBack,
		StateAdopted, StateNotStarted, StateUnknown, StateAbandoned} {
		if IsOpen(s) != open[s] {
			t.Errorf("IsOpen(%s) = %v", s, IsOpen(s))
		}
	}
}

// Progress is seen by what moves, never by a time the host wrote.
func TestProgressHashSeesWhatMoves(t *testing.T) {
	base := Entry{State: "running", Percent: 10, Epoch: 1, Steps: json.RawMessage(`[{"name":"job","state":"running","percent":10}]`)}
	same := base
	same.Revision = 99 // a rewrite with nothing that moved
	if progressHash(base) != progressHash(same) {
		t.Error("a rewrite with the same values counts as progress")
	}
	moved := base
	moved.Steps = json.RawMessage(`[{"name":"job","state":"running","percent":11}]`)
	if progressHash(base) == progressHash(moved) {
		t.Error("a step's percent moved and the hash did not")
	}
	bits := base
	bits.Steps = json.RawMessage(`[{"name":"job","state":"running","percent":10,"progress":{"bytesDone":5,"bytesTotal":9}}]`)
	if progressHash(base) == progressHash(bits) {
		t.Error("bytes moved and the hash did not")
	}
	turned := base
	turned.State = "interrupted"
	if progressHash(base) == progressHash(turned) {
		t.Error("the state moved and the hash did not")
	}
}

func TestHostWide(t *testing.T) {
	for kind, want := range map[string]bool{"host_set": true, "host": true, "write": false, "job": false, "create": false} {
		if hostWide(kind) != want {
			t.Errorf("hostWide(%q)", kind)
		}
	}
	if !clusteredHostSwitch("hyperv.switch_remove") || !clusteredHostSwitch("hyperv.switch_set_external") || clusteredHostSwitch("hyperv.switch_create") {
		t.Error("the switch actions a cluster node refuses")
	}
}
