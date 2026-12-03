package winevent

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/eventrules"
)

func (f *fakeBackend) GetConfig(ch string) (ChannelConfig, error) {
	for k, v := range f.cfg {
		if eventrules.EqualFold(k, ch) {
			return *v, nil
		}
	}
	return ChannelConfig{}, ErrNotFound
}

func (f *fakeBackend) SetConfig(ch string, c ChannelConfig) error {
	if f.setErr != nil {
		return f.setErr
	}
	for k, v := range f.cfg {
		if eventrules.EqualFold(k, ch) {
			c.Type = v.Type
			*v = c
			f.sets = append(f.sets, ch)
			return nil
		}
	}
	return ErrNotFound
}

func (f *fakeBackend) Stats(ch string) (int64, int64, error) {
	return f.counts[ch], f.counts[ch] * 1000, nil
}

func (f *fakeBackend) BackupDir() (string, error) { return f.dir, nil }

func (f *fakeBackend) FreeBytes() (uint64, error) { return f.free, f.freeErr }

func (f *fakeBackend) ClearLog(ch, path string) error {
	if f.clearErr != nil {
		return f.clearErr
	}
	if !f.clearLeavesNoFile {
		if err := os.WriteFile(path, []byte("backup of "+ch), 0o600); err != nil {
			return err
		}
	}
	f.counts[ch] = 0
	f.clears = append(f.clears, ch)
	return nil
}

const gib = int64(1) << 30

func manageBackend(t *testing.T) *fakeBackend {
	t.Helper()
	be := newBackend()
	be.dir = t.TempDir()
	be.free = 100 * uint64(gib)
	be.counts = map[string]int64{"Application": 50, "Security": 9}
	be.cfg = map[string]*ChannelConfig{
		"Application": {Type: "admin", Enabled: true, MaxSize: 20 << 20},
		"Security":    {Type: "admin", Enabled: true, MaxSize: 128 << 20},
		"Vendor/Ops":  {Type: "operational", Enabled: true, MaxSize: 1 << 20, Retention: true},
		"Vendor/An":   {Type: "analytic", Enabled: false, MaxSize: 1 << 20},
	}
	return be
}

func manageInput(op, ch string, s *eventrules.Setting) eventrules.Input {
	return eventrules.Input{V: eventrules.ManageVersion, Op: op, Rules: eventrules.Version, Channels: []string{ch}, Setting: s}
}

func size(n int64) *int64 { return &n }

func change(t *testing.T, be Backend, in eventrules.Input) eventrules.Change {
	t.Helper()
	o := exec(t, be, in, Options{})
	if o.res.Change == nil {
		t.Fatalf("no change line: %+v", o.res)
	}
	return *o.res.Change
}

func TestConfigureSetsSizeModeAndEnabledAndReportsBeforeAndAfter(t *testing.T) {
	be := manageBackend(t)
	off := false
	c := change(t, be, manageInput(eventrules.OpConfigure, "Vendor/Ops", &eventrules.Setting{MaxSize: size(8 << 20), Mode: eventrules.ModeArchive, Enabled: &off}))
	if !c.Applied || c.Note != "" {
		t.Fatalf("not applied: %+v", c)
	}
	if c.Before.MaxSize != 1<<20 || c.Before.Mode != eventrules.ModeKeep || !c.Before.Enabled {
		t.Fatalf("before: %+v", c.Before)
	}
	if c.After.MaxSize != 8<<20 || c.After.Mode != eventrules.ModeArchive || c.After.Enabled {
		t.Fatalf("after: %+v", c.After)
	}
	if got := be.cfg["Vendor/Ops"]; !got.Retention || !got.AutoBackup {
		t.Fatalf("flags: %+v", got)
	}
}

func TestUndoRestoresWhatTheChangeReported(t *testing.T) {
	be := manageBackend(t)
	first := change(t, be, manageInput(eventrules.OpConfigure, "Application", &eventrules.Setting{MaxSize: size(64 << 20), Mode: eventrules.ModeArchive}))
	b := first.Before
	back := change(t, be, manageInput(eventrules.OpUndo, "Application", &eventrules.Setting{MaxSize: &b.MaxSize, Mode: b.Mode, Enabled: &b.Enabled}))
	if !back.Applied || *be.cfg["Application"] != (ChannelConfig{Type: "admin", Enabled: true, MaxSize: 20 << 20}) {
		t.Fatalf("not restored: %+v %+v", back, be.cfg["Application"])
	}
}

func TestSecurityLogIsOnlyEverOverwriteAsNeeded(t *testing.T) {
	for _, mode := range []string{eventrules.ModeKeep, eventrules.ModeArchive} {
		be := manageBackend(t)
		c := change(t, be, manageInput(eventrules.OpConfigure, "Security", &eventrules.Setting{Mode: mode}))
		if c.Applied || !strings.Contains(c.Note, "overwrite events as needed") || len(be.sets) != 0 {
			t.Fatalf("%s: %+v", mode, c)
		}
	}
	be := manageBackend(t)
	if c := change(t, be, manageInput(eventrules.OpConfigure, "Security", &eventrules.Setting{MaxSize: size(256 << 20)})); !c.Applied {
		t.Fatalf("growing it is allowed: %+v", c)
	}
}

func TestSecurityLogKeptByPolicyCannotBeLeftNonOverwriting(t *testing.T) {
	be := manageBackend(t)
	be.cfg["Security"].Retention = true
	c := change(t, be, manageInput(eventrules.OpConfigure, "Security", &eventrules.Setting{MaxSize: size(256 << 20)}))
	if c.Applied {
		t.Fatalf("a size change that leaves it non-overwriting must be refused: %+v", c)
	}
	if c := change(t, be, manageInput(eventrules.OpConfigure, "Security", &eventrules.Setting{Mode: eventrules.ModeOverwrite})); !c.Applied {
		t.Fatalf("overwrite as needed is the way out: %+v", c)
	}
}

func TestShrinkingTheSecurityLogNeedsTheNamesTyped(t *testing.T) {
	be := manageBackend(t)
	in := manageInput(eventrules.OpConfigure, "Security", &eventrules.Setting{MaxSize: size(64 << 20)})
	if c := change(t, be, in); c.Applied || !strings.Contains(c.Note, "names typed") {
		t.Fatalf("shrunk without confirmation: %+v", c)
	}
	in.Confirmed = true
	if c := change(t, be, in); !c.Applied || c.After.MaxSize != 64<<20 {
		t.Fatalf("confirmed: %+v", c)
	}
}

func TestDoNotOverwriteIsRefusedWhileTheComputerStopsOnAuditFailure(t *testing.T) {
	for _, v := range []int{1, 2} {
		be := manageBackend(t)
		be.crash = &v
		c := change(t, be, manageInput(eventrules.OpConfigure, "Application", &eventrules.Setting{Mode: eventrules.ModeKeep}))
		if c.Applied || !strings.Contains(c.Note, "stops when its Security log cannot record") || c.Crash == nil || c.Crash.Value != v {
			t.Fatalf("value %d: %+v", v, c)
		}
	}
	zero, be := 0, manageBackend(t)
	be.crash = &zero
	if c := change(t, be, manageInput(eventrules.OpConfigure, "Application", &eventrules.Setting{Mode: eventrules.ModeKeep})); !c.Applied {
		t.Fatalf("value 0: %+v", c)
	}
}

func TestApplicationSystemAndSecurityStayOn(t *testing.T) {
	off := false
	be := manageBackend(t)
	for _, ch := range []string{"Application", "Security"} {
		if c := change(t, be, manageInput(eventrules.OpConfigure, ch, &eventrules.Setting{Enabled: &off})); c.Applied || !strings.Contains(c.Note, "turned off") {
			t.Fatalf("%s: %+v", ch, c)
		}
	}
}

func TestALargerSizeNeedsFreeSpacePlusAGiB(t *testing.T) {
	be := manageBackend(t)
	be.free = uint64(gib) + 100<<20
	if c := change(t, be, manageInput(eventrules.OpConfigure, "Application", &eventrules.Setting{MaxSize: size(200 << 20)})); c.Applied || !strings.Contains(c.Note, "free space") {
		t.Fatalf("not enough space: %+v", c)
	}
	if c := change(t, be, manageInput(eventrules.OpConfigure, "Application", &eventrules.Setting{MaxSize: size(100 << 20)})); !c.Applied {
		t.Fatalf("enough space: %+v", c)
	}
	// Shrinking needs no space.
	be.free = 0
	if c := change(t, be, manageInput(eventrules.OpConfigure, "Application", &eventrules.Setting{MaxSize: size(2 << 20)})); !c.Applied {
		t.Fatalf("shrinking: %+v", c)
	}
}

func TestAChangeThatChangesNothingSaysSoAndWindowsRefusalIsReported(t *testing.T) {
	be := manageBackend(t)
	if c := change(t, be, manageInput(eventrules.OpConfigure, "Application", &eventrules.Setting{MaxSize: size(20 << 20)})); c.Applied || !strings.Contains(c.Note, "already") {
		t.Fatalf("unchanged: %+v", c)
	}
	be.setErr = errors.New("boom")
	if c := change(t, be, manageInput(eventrules.OpConfigure, "Application", &eventrules.Setting{MaxSize: size(30 << 20)})); c.Applied || !strings.Contains(c.Note, "Windows refused") {
		t.Fatalf("refused: %+v", c)
	}
	o := exec(t, be, manageInput(eventrules.OpConfigure, "Nope", &eventrules.Setting{MaxSize: size(30 << 20)}), Options{})
	if len(o.res.Errors) != 1 || o.res.Errors[0].Code != eventrules.ErrCodeNotFound {
		t.Fatalf("missing channel: %+v", o.res.Errors)
	}
}

func clearOf(t *testing.T, be Backend, ch string) eventrules.Cleared {
	t.Helper()
	o := exec(t, be, manageInput(eventrules.OpClear, ch, nil), Options{})
	if o.res.Cleared == nil {
		t.Fatalf("no cleared line: %+v", o.res)
	}
	return *o.res.Cleared
}

func TestClearSavesABackupFirstAndReportsItsHash(t *testing.T) {
	be := manageBackend(t)
	c := clearOf(t, be, "Application")
	if !c.Cleared || c.CountBefore != 50 || c.CountAfter != 0 || c.Note != "" {
		t.Fatalf("%+v", c)
	}
	if !strings.HasPrefix(c.Backup, "EasyRMM-cleared-Application-") || !strings.HasSuffix(c.Backup, ".evtx") || len(c.BackupSHA256) != 64 || c.BackupSize == 0 {
		t.Fatalf("backup: %+v", c)
	}
	if _, err := os.Stat(filepath.Join(be.dir, c.Backup)); err != nil {
		t.Fatal(err)
	}
}

func TestAChannelNameWithASlashMakesASafeFileName(t *testing.T) {
	n := backupName(`Microsoft-Windows-X/Operational`, time.Date(2026, 12, 3, 4, 5, 6, 0, time.UTC))
	if n != "EasyRMM-cleared-Microsoft-Windows-X-Operational-20261203T040506Z.evtx" {
		t.Fatal(n)
	}
}

func TestClearRefusedWithoutSpaceForTheBackupAndLeavesTheLog(t *testing.T) {
	be := manageBackend(t)
	be.free = uint64(gib) - 1
	c := clearOf(t, be, "Application")
	if c.Cleared || !strings.Contains(c.Note, "not enough free space") || c.CountAfter != 50 || len(be.clears) != 0 {
		t.Fatalf("%+v", c)
	}
}

func TestClearOnlyAdminAndOperationalLogs(t *testing.T) {
	be := manageBackend(t)
	if c := clearOf(t, be, "Vendor/An"); c.Cleared || !strings.Contains(c.Note, "Admin and Operational") || len(be.clears) != 0 {
		t.Fatalf("%+v", c)
	}
}

func TestAFailedClearReportsTheLogAsNotCleared(t *testing.T) {
	be := manageBackend(t)
	be.clearErr = errors.New("access is denied")
	c := clearOf(t, be, "Application")
	if c.Cleared || c.CountAfter != 50 || c.Backup != "" || !strings.Contains(c.Note, "did not clear") {
		t.Fatalf("%+v", c)
	}
}

func TestAClearThatEmptiedTheLogWithoutItsBackupIsReportedInRed(t *testing.T) {
	be := manageBackend(t)
	be.clearLeavesNoFile = true
	c := clearOf(t, be, "Application")
	if !c.Cleared || c.Backup != "" || !strings.Contains(c.Note, "events may be lost") {
		t.Fatalf("%+v", c)
	}
}

func TestOldBackupsAreDeletedAndOthersKept(t *testing.T) {
	be := manageBackend(t)
	old := filepath.Join(be.dir, "EasyRMM-cleared-Old-20260101T000000Z.evtx")
	young := filepath.Join(be.dir, "EasyRMM-cleared-Young-20261201T000000Z.evtx")
	other := filepath.Join(be.dir, "somebody-elses.evtx")
	for _, p := range []string{old, young, other} {
		if err := os.WriteFile(p, []byte("x"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	past := be.Now().Add(-31 * 24 * time.Hour)
	for _, p := range []string{old, other} {
		if err := os.Chtimes(p, past, past); err != nil {
			t.Fatal(err)
		}
	}
	// The fake's clock is fixed in 2026; make the "now" the files are judged by
	// the same one.
	pruneBackups(be.dir, be.Now())
	for p, want := range map[string]bool{old: false, young: true, other: true} {
		if _, err := os.Stat(p); (err == nil) != want {
			t.Fatalf("%s exists=%v want %v", filepath.Base(p), err == nil, want)
		}
	}
}

func TestInputRulesForChanges(t *testing.T) {
	ok := manageInput(eventrules.OpConfigure, "Application", &eventrules.Setting{MaxSize: size(1 << 20)})
	if err := ok.Check(); err != nil {
		t.Fatal(err)
	}
	for name, mut := range map[string]func(*eventrules.Input){
		"version 1":      func(i *eventrules.Input) { i.V = 1 },
		"no setting":     func(i *eventrules.Input) { i.Setting = nil },
		"empty setting":  func(i *eventrules.Input) { i.Setting = &eventrules.Setting{} },
		"odd size":       func(i *eventrules.Input) { i.Setting = &eventrules.Setting{MaxSize: size(1<<20 + 1)} },
		"tiny size":      func(i *eventrules.Input) { i.Setting = &eventrules.Setting{MaxSize: size(64 << 10)} },
		"huge size":      func(i *eventrules.Input) { i.Setting = &eventrules.Setting{MaxSize: size(5 * gib)} },
		"unknown mode":   func(i *eventrules.Input) { i.Setting = &eventrules.Setting{Mode: "x"} },
		"two channels":   func(i *eventrules.Input) { i.Channels = []string{"A", "B"} },
		"a filter":       func(i *eventrules.Input) { i.Levels = []int{1} },
		"sensitive":      func(i *eventrules.Input) { i.Sensitive = true },
		"clear+setting":  func(i *eventrules.Input) { i.Op = eventrules.OpClear },
		"bad channel":    func(i *eventrules.Input) { i.Channels = []string{"a|b"} },
		"query+settings": func(i *eventrules.Input) { i.Op = eventrules.OpChannels; i.Channels = nil },
	} {
		in := ok
		mut(&in)
		if err := in.Check(); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
	// An undo puts back exactly what was there, even a size Windows ships that is not a multiple of 64 KiB.
	odd := manageInput(eventrules.OpUndo, "Application", &eventrules.Setting{MaxSize: size(1052672)})
	if err := odd.Check(); err != nil {
		t.Errorf("an undo to 1,052,672 bytes: %v", err)
	}
	odd.Op = eventrules.OpConfigure
	if odd.Check() == nil {
		t.Error("a configure to 1,052,672 bytes was accepted")
	}
	q := eventrules.Input{V: eventrules.ManageVersion, Op: eventrules.OpQuery, Channels: []string{"System"}}
	if q.Check() == nil {
		t.Error("a query at version 2 was accepted")
	}
}
