package winevent

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/internal/eventrules"
)

// The operations that change a channel (ADR-0068, Channel settings and
// Clearing a log). Every rule here is the agent's own check of what the
// server already decided: the agent does not trust the server to have
// protected the computer from a full Security log.

// ChannelConfig is a channel's settings as the engine changes them.
type ChannelConfig struct {
	Type       string
	Enabled    bool
	MaxSize    int64
	Retention  bool
	AutoBackup bool
}

func stateOf(c ChannelConfig) eventrules.ChannelState {
	mode, ok := eventrules.ModeOf(c.Retention, c.AutoBackup)
	if !ok {
		mode = ""
	}
	return eventrules.ChannelState{Enabled: c.Enabled, MaxSize: c.MaxSize, Mode: mode, Type: c.Type}
}

func isSecurityLog(channel string) bool { return eventrules.EqualFold(channel, "Security") }

// alwaysOn are the logs Windows does not let anyone disable.
func alwaysOn(channel string) bool {
	for _, n := range []string{"Application", "System", "Security"} {
		if eventrules.EqualFold(channel, n) {
			return true
		}
	}
	return false
}

// desired is the configuration after a setting is applied to the current one.
func desired(cur ChannelConfig, s eventrules.Setting) ChannelConfig {
	d := cur
	if s.MaxSize != nil {
		d.MaxSize = *s.MaxSize
	}
	if s.Mode != "" {
		d.Retention, d.AutoBackup = eventrules.Flags(s.Mode)
	}
	if s.Enabled != nil {
		d.Enabled = *s.Enabled
	}
	return d
}

// refuseChange says why a change must not be made, or "".
func refuseChange(channel string, cur, want ChannelConfig, crash int, crashSet bool, confirmed bool, free uint64, freeKnown bool) string {
	curMode, _ := eventrules.ModeOf(cur.Retention, cur.AutoBackup)
	wantMode, ok := eventrules.ModeOf(want.Retention, want.AutoBackup)
	if !ok {
		return "Windows does not allow archiving without keeping events."
	}
	security := isSecurityLog(channel)
	if security && wantMode != eventrules.ModeOverwrite {
		return "The Security log is only set to overwrite events as needed: a full log that cannot overwrite can stop the computer."
	}
	if !security && wantMode == eventrules.ModeKeep && curMode != eventrules.ModeKeep && crashSet && (crash == 1 || crash == 2) {
		return "This computer stops when its Security log cannot record, so no log is set not to overwrite through EasyRMM."
	}
	if !want.Enabled && cur.Enabled && alwaysOn(channel) {
		return "Windows does not let the " + channel + " log be turned off."
	}
	if security && want.MaxSize < cur.MaxSize && !confirmed {
		return "Making the Security log smaller loses its oldest events: it needs the names typed."
	}
	if want.MaxSize > cur.MaxSize && freeKnown && uint64(want.MaxSize-cur.MaxSize)+eventrules.FreeSpaceMargin > free { //nolint:gosec // positive by the comparison
		return "There is not enough free space on the log's volume: it needs the larger size and 1 GiB more."
	}
	return ""
}

func (r *run) manage(in eventrules.Input) error {
	if in.Op == eventrules.OpClear {
		return r.clearLog(in)
	}
	return r.configure(in)
}

func (r *run) configure(in eventrules.Input) error {
	ch := in.Channels[0]
	cur, err := r.be.GetConfig(ch)
	if err != nil {
		return writeFailure(r.lw, ch, err)
	}
	crash, crashSet := r.be.CrashOnAuditFail()
	line := eventrules.Change{T: eventrules.LineChange, Channel: ch, Before: stateOf(cur), After: stateOf(cur),
		Crash: &eventrules.Crash{T: eventrules.LineCrash, Value: crash, Set: crashSet}}
	want := desired(cur, *in.Setting)
	free, freeErr := r.be.FreeBytes()
	if why := refuseChange(ch, cur, want, crash, crashSet, in.Confirmed, free, freeErr == nil); why != "" {
		line.Note = why
		return r.endChange(line)
	}
	if want == cur {
		line.Note = "The log already has these settings."
		return r.endChange(line)
	}
	if err := r.be.SetConfig(ch, want); err != nil {
		line.Note = truncate("Windows refused the change: "+err.Error(), 512)
		return r.endChange(line)
	}
	got, err := r.be.GetConfig(ch)
	if err != nil {
		line.Note = "The change was made but the log's settings could not be read back."
		return r.endChange(line)
	}
	line.After = stateOf(got)
	line.Applied = got == want
	if !line.Applied {
		line.Note = "Windows kept other settings than the ones asked for."
	}
	return r.endChange(line)
}

func (r *run) endChange(c eventrules.Change) error {
	if err := r.lw.write(c); err != nil {
		return err
	}
	return r.lw.write(eventrules.End{T: eventrules.LineEnd, Complete: true, StoppedBy: eventrules.StopEnd})
}

// backupName is the file a clear saves the log to: the channel's name with
// every character outside letters, digits, dot, dash and underscore replaced.
func backupName(channel string, now time.Time) string {
	return "EasyRMM-cleared-" + safeName(channel) + "-" + now.UTC().Format("20060102T150405Z") + ".evtx"
}

// pruneBackups deletes this tool's backups older than the keep time, and only
// files by its own name.
func pruneBackups(dir string, now time.Time) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	for _, e := range entries {
		if e.IsDir() || !strings.HasPrefix(e.Name(), "EasyRMM-cleared-") || !strings.HasSuffix(e.Name(), ".evtx") {
			continue
		}
		if info, err := e.Info(); err == nil && now.Sub(info.ModTime()) > eventrules.BackupKeepDays*24*time.Hour {
			_ = os.Remove(filepath.Join(dir, e.Name()))
		}
	}
}

func fileSHA256(path string) (string, int64, error) {
	f, err := os.Open(path) //nolint:gosec // a backup this run named
	if err != nil {
		return "", 0, err
	}
	defer func() { _ = f.Close() }()
	h := sha256.New()
	n, err := io.Copy(h, f)
	return hex.EncodeToString(h.Sum(nil)), n, err
}

func (r *run) clearLog(in eventrules.Input) error {
	ch := in.Channels[0]
	cur, err := r.be.GetConfig(ch)
	if err != nil {
		return writeFailure(r.lw, ch, err)
	}
	rep := eventrules.Cleared{T: eventrules.LineCleared, Channel: ch}
	var upload *eventrules.FileLine
	finish := func(note string) error {
		rep.Note = note
		if err := r.lw.write(rep); err != nil {
			return err
		}
		if upload != nil {
			if err := r.lw.write(*upload); err != nil {
				return err
			}
		}
		return r.lw.write(eventrules.End{T: eventrules.LineEnd, Complete: true, StoppedBy: eventrules.StopEnd})
	}
	if cur.Type != "admin" && cur.Type != "operational" {
		return finish("Only Admin and Operational logs are cleared.")
	}
	count, size, err := r.be.Stats(ch)
	if err != nil {
		return writeFailure(r.lw, ch, err)
	}
	rep.CountBefore, rep.SizeBefore, rep.CountAfter = count, size, count
	dir, err := r.be.BackupDir()
	if err != nil {
		return finish("The folder for the backup could not be made: " + err.Error())
	}
	free, err := r.be.FreeBytes()
	if err != nil {
		return finish("The free space for the backup could not be read: " + err.Error())
	}
	if uint64(size)+eventrules.FreeSpaceMargin > free { //nolint:gosec // a size
		return finish("There is not enough free space for the backup: it needs the log's size and 1 GiB more. The log was not cleared.")
	}
	pruneBackups(dir, r.be.Now())
	name := backupName(ch, r.be.Now())
	path := filepath.Join(dir, name)
	clearErr := r.be.ClearLog(ch, path)
	if after, _, err := r.be.Stats(ch); err == nil {
		rep.CountAfter = after
	}
	sum, n, herr := fileSHA256(path)
	if herr == nil {
		rep.Backup, rep.BackupSize, rep.BackupSHA256 = name, n, sum
	}
	switch {
	case clearErr != nil:
		if herr == nil {
			_ = os.Remove(path)
			rep.Backup, rep.BackupSize, rep.BackupSHA256 = "", 0, ""
		}
		return finish(truncate("Windows did not clear the log: "+clearErr.Error(), 512))
	case herr != nil && count > 0:
		rep.Cleared = rep.CountAfter < count
		return finish(fmt.Sprintf("The log was cleared but its backup was not found (%s). The events may be lost.", errText(herr)))
	}
	rep.Cleared = true
	// A backup of at most 64 MiB packed is handed back for download; a larger
	// one stays on the computer and the note says so.
	if herr == nil {
		line, ok, why := r.zipBackup(path, name)
		if ok {
			upload = &line
		}
		return finish(why)
	}
	return finish("")
}

func errText(err error) string {
	if errors.Is(err, os.ErrNotExist) {
		return "no file"
	}
	return truncate(err.Error(), 200)
}
