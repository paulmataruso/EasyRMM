package logconfig

import (
	"context"
	"strings"
	"testing"
)

func TestGrantCollectorGrantsWithoutNarrowingAndUndoesApartFromConfigure(t *testing.T) {
	f := newFake()
	psACL := defaultACL + "(A;;0x1;;;AU)"
	f.acl["Security"] = defaultACL
	f.acl["Microsoft-Windows-PowerShell/Operational"] = psACL
	w := newWin(t, f, Settings{})
	rep := w.GrantCollector(context.Background())
	sid := CollectorSID()
	if status(rep, "collect.access.Security") != StatusSet || !grantsRead(f.acl["Security"], sid) {
		t.Errorf("Security: %s %s", status(rep, "collect.access.Security"), f.acl["Security"])
	}
	// Only the grant: the PowerShell log keeps its other readers.
	if ps := f.acl["Microsoft-Windows-PowerShell/Operational"]; !grantsRead(ps, sid) || !strings.Contains(ps, "(A;;0x1;;;AU)") {
		t.Errorf("PowerShell log: %s", ps)
	}
	if status(rep, "collect.access.System") != StatusSkipped {
		t.Errorf("a log that is not here: %s", status(rep, "collect.access.System"))
	}
	// Configure logging's undo, which runs each hour while it is off, leaves
	// the collector's grants alone.
	w.Undo(context.Background())
	if !grantsRead(f.acl["Security"], sid) {
		t.Fatal("Configure logging's undo took the collector's access away")
	}
	// A second grant writes nothing.
	n := len(f.calls)
	w.GrantCollector(context.Background())
	for _, c := range f.calls[n:] {
		if strings.Contains(c, "/ca:") {
			t.Errorf("second grant wrote: %s", c)
		}
	}
	rep = w.UndoCollector(context.Background())
	if f.acl["Security"] != defaultACL || f.acl["Microsoft-Windows-PowerShell/Operational"] != psACL {
		t.Errorf("undo: %v", f.acl)
	}
	if status(rep, "collect.access.Security") != StatusRemoved {
		t.Errorf("undo status: %s", status(rep, "collect.access.Security"))
	}
}

func TestGrantCollectorLeavesAnOwnedListAndSaysWhy(t *testing.T) {
	f := newFake()
	f.acl["Security"] = defaultACL
	f.str[`HKLM\SOFTWARE\Policies\Microsoft\Windows\EventLog\Security|ChannelAccess`] = defaultACL
	w := newWin(t, f, Settings{})
	rep := w.GrantCollector(context.Background())
	if status(rep, "collect.access.Security") != StatusManaged || f.acl["Security"] != defaultACL {
		t.Errorf("an owned list: %s %s", status(rep, "collect.access.Security"), f.acl["Security"])
	}
}
