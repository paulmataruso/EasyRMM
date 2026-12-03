package main

import (
	"context"
	"runtime"
	"sync"
	"testing"

	"github.com/paulmataruso/easyrmm/agent/logconfig"
	"github.com/paulmataruso/easyrmm/agent/settings"
)

func TestSupervisorsDoNothingWithoutASetting(t *testing.T) {
	h := newHarness(t)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	sa := &settings.Agent{}
	h.e.superviseLogging(ctx, sa, nil)
	h.e.superviseCollection(ctx, nil, sa)
	var g sync.WaitGroup
	h.e.startLogging(ctx, &g, sa, nil)
	h.e.startCollected(ctx, &g, nil, sa)
	g.Wait()
	for _, c := range h.calls {
		t.Errorf("a command ran without a setting: %s", c)
	}
}

func TestCollectCommandsRefuseBadUse(t *testing.T) {
	h := newHarness(t)
	ctx := context.Background()
	if h.e.collect(ctx, []string{"extra"}) == nil {
		t.Error("collect took an argument")
	}
	if h.e.collect(ctx, nil) == nil {
		t.Error("collect without a spool")
	}
	if h.e.collectUnit(nil) == nil || h.e.collectUnit([]string{"restart"}) == nil {
		t.Error("collect-unit took a bad verb")
	}
	if collectSpool() == "" {
		t.Error("no spool directory")
	}
}

func TestLoggingSettingsDefaultToCommandLinesOn(t *testing.T) {
	set := loggingSettings(&settings.Agent{})
	if !set.CommandLines || set.DomainControllers {
		t.Errorf("%+v", set)
	}
}

func TestReportLoggingAndUndoOnUninstall(t *testing.T) {
	h := newHarness(t)
	h.e.reportLogging(true, logconfig.Report{Items: []logconfig.Item{
		{ID: "a", Status: logconfig.StatusFailed}, {ID: "b", Status: logconfig.StatusInPlace},
		{ID: "c", Status: logconfig.StatusManaged}, {ID: "d", Status: logconfig.StatusSet},
	}})
	h.e.reportLogging(false, logconfig.Report{})
	// Nothing recorded: nothing to undo, and no error.
	h.e.loggingUndo()
	// A recorded persistent journal is left in place, and the record goes.
	store := logconfig.NewStore(h.e.paths.State())
	if err := store.Save(logconfig.Record{Changes: []logconfig.Change{{ID: "journal.persistent", Absent: true, Set: "dir"}}}); err != nil {
		t.Fatal(err)
	}
	h.e.loggingUndo()
	if len(store.Load().Changes) != 0 {
		t.Error("the record stayed after the undo")
	}
	if _, ok := jobsUID(); ok {
		t.Log("this computer has an easyrmm-jobs user")
	}
	switch c := h.e.newLogConfigurer(logconfig.Settings{}).(type) {
	case *logconfig.Linux:
		if runtime.GOOS == "windows" {
			t.Error("the Linux configurer on Windows")
		}
	case *logconfig.Windows:
		if runtime.GOOS != "windows" {
			t.Error("the Windows configurer on", runtime.GOOS)
		}
	default:
		t.Errorf("unknown configurer %T", c)
	}
}

func TestCollectPlan(t *testing.T) {
	cases := []struct {
		name                              string
		on, held, canInstall, spool, runs bool
		want                              collectStep
	}{
		{"never set, nothing installed", false, false, true, false, false, stepNothing},
		{"installed by hand, no setting", false, false, true, true, false, stepStart},
		{"installed by hand, running", false, false, true, true, true, stepNothing},
		{"turned on, not installed", true, true, true, false, false, stepStart},
		{"turned on, no way to install", true, true, false, false, false, stepNothing},
		{"turned on, spool there, not running", true, true, false, true, false, stepStart},
		{"turned on, all running", true, true, true, true, true, stepNothing},
		{"turned off, spool", false, true, true, true, true, stepStop},
		{"turned off, running without spool", false, true, true, false, true, stepStop},
		{"turned off, nothing", false, true, true, false, false, stepNothing},
	}
	for _, c := range cases {
		if got := collectPlan(c.on, c.held, c.canInstall, c.spool, c.runs); got != c.want {
			t.Errorf("%s: %d, want %d", c.name, got, c.want)
		}
	}
}
