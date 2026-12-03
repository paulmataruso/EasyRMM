package logconfig

import (
	"context"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/winpolicy"
)

func TestServiceSIDIsWindows(t *testing.T) {
	// TrustedInstaller's SID, which Windows documents.
	if got, want := serviceSID("TrustedInstaller"), "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464"; got != want {
		t.Errorf("serviceSID = %s, want %s", got, want)
	}
	if !strings.HasPrefix(CollectorSID(), "S-1-5-80-") {
		t.Error(CollectorSID())
	}
}

func TestSDDLEdits(t *testing.T) {
	const sid = "S-1-5-80-1-2-3-4-5"
	in := "O:BAG:SYD:(A;;0xf0007;;;SY)(A;;0x7;;;BA)(A;;0x1;;;S-1-5-32-573)(A;;0x3;;;AU)(A;;0x1;;;S-1-5-21-1-2-3-1000)(D;;0x2;;;BG)"
	got, ok := withRead(in, sid)
	if !ok || !strings.HasSuffix(got, "(A;;0x1;;;"+sid+")") || !grantsRead(got, sid) {
		t.Errorf("withRead: %s", got)
	}
	if again, _ := withRead(got, sid); again != got {
		t.Error("granting twice changed the list")
	}
	got, ok = onlyReaders(in, "S-1-5-18", "S-1-5-32-544", "S-1-5-32-573", sid)
	if !ok {
		t.Fatal("not understood")
	}
	for _, want := range []string{"(A;;0xf0007;;;SY)", "(A;;0x7;;;BA)", "(A;;0x1;;;S-1-5-32-573)", "(A;;0x2;;;AU)", "(D;;0x2;;;BG)"} {
		if !strings.Contains(got, want) {
			t.Errorf("%s missing from %s", want, got)
		}
	}
	if strings.Contains(got, "S-1-5-21-1-2-3-1000") {
		t.Errorf("an entry with only the read right stayed: %s", got)
	}
	// Symbolic rights, or no list at all, are not edited.
	if _, ok := withRead("D:(A;;GR;;;SY)", sid); ok {
		t.Error("symbolic rights were edited")
	}
	if _, ok := onlyReaders("nothing", sid); ok {
		t.Error("no list was edited")
	}
	// A system access list after the entries stays.
	got, _ = withRead("D:(A;;0x1;;;SY)S:(AU;SA;0x1;;;WD)", sid)
	if !strings.HasSuffix(got, "S:(AU;SA;0x1;;;WD)") || !strings.Contains(got, sid) {
		t.Errorf("tail lost: %s", got)
	}
}

const defaultACL = "O:BAG:SYD:(A;;0xf0007;;;SY)(A;;0x7;;;BA)(A;;0x1;;;S-1-5-32-573)"

func TestWindowsGivesTheCollectorReadAndNarrowsPowerShellLogs(t *testing.T) {
	f := newFake()
	psACL := defaultACL + "(A;;0x1;;;AU)(A;;0x3;;;S-1-5-21-1-2-3-1000)"
	f.acl["Security"] = defaultACL
	f.acl["Microsoft-Windows-PowerShell/Operational"] = psACL
	f.acl[classicPowerShell] = psACL
	w := newWin(t, f, Settings{})
	rep := w.Apply(context.Background())
	sid := CollectorSID()
	if status(rep, "log.access.Security") != StatusSet || !grantsRead(f.acl["Security"], sid) {
		t.Errorf("Security: %s %s", status(rep, "log.access.Security"), f.acl["Security"])
	}
	ps := f.acl["Microsoft-Windows-PowerShell/Operational"]
	if !grantsRead(ps, sid) || grantsRead(ps, "S-1-5-11") || !strings.Contains(ps, "(A;;0x2;;;S-1-5-21-1-2-3-1000)") {
		t.Errorf("PowerShell log: %s", ps)
	}
	if status(rep, "log.access."+classicPowerShell) != StatusSet || strings.Contains(f.str[classicKey+"|CustomSD"], "AU") {
		t.Errorf("classic log: %v", f.str)
	}
	if status(rep, "log.access.System") != StatusSkipped {
		t.Errorf("a log that is not here: %s", status(rep, "log.access.System"))
	}
	// A second run changes nothing.
	n := len(f.calls)
	rep = w.Apply(context.Background())
	for _, c := range f.calls[n:] {
		if strings.Contains(c, "/ca:") || strings.Contains(c, "CustomSD /t") {
			t.Errorf("second run wrote: %s", c)
		}
	}
	// Undo puts every list back.
	w.Undo(context.Background())
	if f.acl["Security"] != defaultACL || f.acl["Microsoft-Windows-PowerShell/Operational"] != psACL {
		t.Errorf("undo: %v", f.acl)
	}
	if _, has := f.str[classicKey+"|CustomSD"]; has {
		t.Error("the classic log's CustomSD was not removed again")
	}
}

func TestWindowsLeavesAnOwnedChannelListAndSaysHowToCollect(t *testing.T) {
	f := newFake()
	f.acl["Security"] = defaultACL
	f.str[`HKLM\SOFTWARE\Policies\Microsoft\Windows\EventLog\Security|ChannelAccess`] = defaultACL
	w := newWin(t, f, Settings{})
	rep := w.Apply(context.Background())
	if status(rep, "log.access.Security") != StatusManaged || f.acl["Security"] != defaultACL {
		t.Errorf("an owned list: %s %s", status(rep, "log.access.Security"), f.acl["Security"])
	}
	var detail string
	for _, i := range rep.Items {
		if i.ID == "log.access.Security" {
			detail = i.Detail
		}
	}
	if !strings.Contains(detail, CollectorSID()) {
		t.Errorf("no advice to add the collector's SID: %s", detail)
	}
	// Where the policy already grants the collector, the channel is collected.
	f.acl["Security"] = defaultACL + "(A;;0x1;;;" + CollectorSID() + ")"
	if status(newWin2(t, f).Apply(context.Background()), "log.access.Security") != StatusInPlace {
		t.Error("a list that grants the collector is not in place")
	}
}

func newWin2(t *testing.T, f *fake) *Windows { return newWin(t, f, Settings{}) }

func TestWindowsChannelListFollowsTheReader(t *testing.T) {
	f := newFake()
	f.acl["Security"] = defaultACL
	f.acl["Microsoft-Windows-Sysmon/Operational"] = defaultACL
	w := newWin(t, f, Settings{})
	w.Owners = readerAnswering(func(kind, id string) OwnerAnswer {
		if kind == "registry" && strings.HasSuffix(id, `EventLog\Security`) {
			return OwnerAnswer{Result: winpolicy.ResultCannotTell, Reasons: []string{winpolicy.ReasonMDM}}
		}
		return OwnerAnswer{Result: winpolicy.ResultNone}
	})
	rep := w.Apply(context.Background())
	if status(rep, "log.access.Security") != StatusCheck || f.acl["Security"] != defaultACL {
		t.Errorf("a list the reader cannot place was written: %s", status(rep, "log.access.Security"))
	}
	if status(rep, "log.access.Microsoft-Windows-Sysmon/Operational") != StatusSet {
		t.Error("a list with no owner was not set")
	}
}

func TestWindowsUndoLeavesAListChangedSince(t *testing.T) {
	f := newFake()
	f.acl["Security"] = defaultACL
	w := newWin(t, f, Settings{})
	w.Apply(context.Background())
	f.acl["Security"] += "(A;;0x1;;;AU)"
	rep := w.Undo(context.Background())
	if status(rep, "log.access.Security") != StatusLeft {
		t.Errorf("undo: %s", status(rep, "log.access.Security"))
	}
}
