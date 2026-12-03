package winevent

import (
	"archive/zip"
	"compress/gzip"
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/internal/eventrules"
)

// Slice 2 and 5 of ADR-0068 in the agent: the list of archived logs, counts,
// and the files a run hands back (an .evtx, a file of lines, a clear's
// backup).

// ArchiveInfo is an archived log in the computer's log folder.
type ArchiveInfo struct {
	// Name is the file's name without its extension.
	Name     string
	Size     int64
	Modified time.Time
}

func runArchives(in eventrules.Input, be Backend, lw *lineWriter) error {
	list, err := be.Archives()
	if err != nil {
		return writeFailure(lw, "", err)
	}
	sort.Slice(list, func(i, j int) bool { return list[i].Modified.After(list[j].Modified) })
	n := 0
	for _, a := range list {
		if !eventrules.ValidArchiveName(a.Name) || !in.Sensitive && eventrules.IsSecurity(a.Name) {
			continue
		}
		if n >= eventrules.MaxArchives {
			break
		}
		ch, _ := eventrules.ArchiveChannel(a.Name)
		if err := lw.write(eventrules.ArchiveLine{T: eventrules.LineArchive, Name: a.Name, Channel: ch, Size: a.Size,
			Modified: a.Modified.UTC().Format(time.RFC3339)}); err != nil {
			return err
		}
		n++
	}
	return lw.write(eventrules.End{T: eventrules.LineEnd, Complete: true, Returned: n, StoppedBy: eventrules.StopEnd,
		Clock: be.Now().UTC().Format(time.RFC3339Nano)})
}

type groupKey struct {
	provider  string
	id, level int
}

// summarize counts the events of the channels per provider, ID and level and
// per hour or day, reading no message (ADR-0068, Counts). It stops at the
// events-read bound or its time, and says how far back it counted.
func (r *run) summarize(ctx context.Context, srcs []*source) error {
	bucket, err := eventrules.SummaryBucket(r.in.Time, r.be.Now())
	if err != nil {
		return writeFailure(r.lw, "", err)
	}
	groups := map[groupKey]int64{}
	buckets := map[time.Time]int64{}
	var total int64
	var oldest time.Time
	stopped := ""
	for stopped == "" {
		switch {
		case ctx.Err() != nil:
			stopped = eventrules.StopCancel
		case time.Since(r.start) >= r.deadline():
			stopped = eventrules.StopTime
		case r.read >= eventrules.SummaryRead:
			stopped = eventrules.StopRead
		}
		if stopped != "" {
			break
		}
		pick, stop := r.pickNext(ctx, srcs)
		if stop != "" {
			stopped = stop
			break
		}
		p := pick.headP
		pick.head, pick.headP = nil, nil
		r.read++
		if !r.in.Sensitive && (eventrules.IsSecurity(p.Channel) || eventrules.IsSecurity(pick.channel)) {
			r.hiddenEvents++
			continue
		}
		t := pick.headTime
		oldest = t
		total++
		groups[groupKey{p.Provider, p.ID, p.Level}]++
		start := t.UTC().Truncate(time.Hour)
		if bucket == eventrules.BucketDay {
			start = time.Date(t.UTC().Year(), t.UTC().Month(), t.UTC().Day(), 0, 0, 0, 0, time.UTC)
		}
		buckets[start]++
	}
	for _, f := range r.failures {
		if err := r.lw.write(f); err != nil {
			return err
		}
	}
	sum := eventrules.Summary{T: eventrules.LineSummary, Bucket: bucket, Total: total, Groups: []eventrules.SummaryGroup{}, Buckets: []eventrules.SummaryBucket1{}}
	for k, n := range groups {
		sum.Groups = append(sum.Groups, eventrules.SummaryGroup{Provider: k.provider, ID: k.id, Level: k.level, Count: n})
	}
	sort.Slice(sum.Groups, func(i, j int) bool {
		a, b := sum.Groups[i], sum.Groups[j]
		switch {
		case a.Count != b.Count:
			return a.Count > b.Count
		case a.Provider != b.Provider:
			return a.Provider < b.Provider
		case a.ID != b.ID:
			return a.ID < b.ID
		}
		return a.Level < b.Level
	})
	if len(sum.Groups) > eventrules.SummaryGroups {
		sum.Omitted = len(sum.Groups) - eventrules.SummaryGroups
		sum.Groups = sum.Groups[:eventrules.SummaryGroups]
	}
	starts := make([]time.Time, 0, len(buckets))
	for t := range buckets {
		starts = append(starts, t)
	}
	sort.Slice(starts, func(i, j int) bool { return starts[i].Before(starts[j]) })
	for _, t := range starts {
		sum.Buckets = append(sum.Buckets, eventrules.SummaryBucket1{Start: t.Format(time.RFC3339), Count: buckets[t]})
	}
	if err := r.lw.write(sum); err != nil {
		return err
	}
	end := eventrules.End{T: eventrules.LineEnd, Returned: len(sum.Groups), Read: r.read, StoppedBy: stopped, Hidden: r.hiddenEvents,
		Unreadable: r.unreadable, Clock: r.be.Now().UTC().Format(time.RFC3339Nano),
		Complete: stopped != eventrules.StopCancel && stopped != eventrules.StopTime}
	if stopped == eventrules.StopRead || stopped == eventrules.StopTime {
		if !oldest.IsZero() {
			end.SearchedBack = oldest.UTC().Format(time.RFC3339Nano)
		}
	}
	return r.lw.write(end)
}

// safeName is a channel's name as part of a file's: every character outside
// letters, digits, dot, dash and underscore replaced.
func safeName(channel string) string {
	var b strings.Builder
	for _, c := range channel {
		switch {
		case c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z', c >= '0' && c <= '9', c == '.', c == '-', c == '_':
			b.WriteRune(c)
		default:
			b.WriteByte('-')
		}
	}
	return b.String()
}

func exportName(channels []string, now time.Time) string {
	name := "all"
	if len(channels) == 1 {
		name = safeName(channels[0])
	}
	return "EasyRMM-events-" + name + "-" + now.UTC().Format("20060102T150405Z")
}

func (r *run) fail(code, channel, msg string) error {
	if err := r.lw.write(eventrules.ErrorLine{T: eventrules.LineError, Code: code, Channel: channel, Message: msg}); err != nil {
		return err
	}
	return r.lw.write(eventrules.End{T: eventrules.LineEnd, StoppedBy: eventrules.StopEnd})
}

func humanBytes(n int64) string {
	switch {
	case n >= 1<<30:
		return fmt.Sprintf("%.1f GiB", float64(n)/(1<<30))
	case n >= 1<<20:
		return fmt.Sprintf("%.1f MiB", float64(n)/(1<<20))
	}
	return fmt.Sprintf("%d KiB", (n+1023)/1024)
}

// freeFor checks the folder a file is made in has room: the size the file may
// take and 1 GiB more. It returns a sentence saying why not, or "".
func (r *run) freeFor(need int64) string {
	free, err := r.be.FreeAt(r.opt.FilesDir)
	if err != nil {
		return "The free space for the file could not be read: " + errText(err)
	}
	if uint64(need)+eventrules.FreeSpaceMargin > free { //nolint:gosec // a size
		return fmt.Sprintf("Not enough free space for the file: it needs %s and 1 GiB more. Narrow the time range or free space on the computer.", humanBytes(need))
	}
	return ""
}

// fileLines writes the events a filter selects as JSON lines, gzip-compressed,
// to a file the agent uploads: up to 100,000 events, each held to 8 KiB.
func (r *run) fileLines(ctx context.Context, srcs []*source) error {
	if r.opt.FilesDir == "" {
		return r.fail(eventrules.ErrCodeFailed, "", "This run cannot write a file.")
	}
	if why := r.freeFor(0); why != "" {
		return r.fail(eventrules.ErrCodeFailed, "", why)
	}
	if err := os.MkdirAll(r.opt.FilesDir, 0o700); err != nil {
		return r.fail(eventrules.ErrCodeFailed, "", "The folder for the file could not be made: "+errText(err))
	}
	name := exportName(r.in.Channels, r.be.Now()) + ".jsonl.gz"
	path := filepath.Join(r.opt.FilesDir, name)
	f, err := os.OpenFile(path, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600) //nolint:gosec // in the run's own folder
	if err != nil {
		return r.fail(eventrules.ErrCodeFailed, "", "The file could not be made: "+errText(err))
	}
	gz := gzip.NewWriter(f)
	r.sink = gz
	r.beforeEnd = func() error {
		r.sink = nil
		if err := gz.Close(); err != nil {
			_ = f.Close()
			return err
		}
		if err := f.Close(); err != nil {
			return err
		}
		sum, size, err := fileSHA256(path)
		if err != nil {
			return err
		}
		if size > eventrules.MaxFileBytes {
			_ = os.Remove(path)
			return r.lw.write(eventrules.ErrorLine{T: eventrules.LineError, Code: eventrules.ErrCodeFailed,
				Message: fmt.Sprintf("The file would be %s, over the 64 MiB limit: narrow the time range.", humanBytes(size))})
		}
		return r.lw.write(eventrules.FileLine{T: eventrules.LineFile, Kind: eventrules.FileJSONL, Name: name, Size: size, SHA256: sum, Count: int64(r.returned)})
	}
	return r.merge(ctx, srcs)
}

// fileEvtx exports one log's events to an .evtx and its message metadata,
// packed in one .zip: sized first, and measured again before it is handed
// back.
func (r *run) fileEvtx() error {
	ch := r.in.Channels[0]
	if r.opt.FilesDir == "" {
		return r.fail(eventrules.ErrCodeFailed, ch, "This run cannot write a file.")
	}
	var logSize int64
	if !eventrules.IsArchive(ch) {
		if _, size, err := r.be.Stats(ch); err == nil {
			logSize = size
		} else {
			return writeFailure(r.lw, ch, err)
		}
	}
	if why := r.freeFor(logSize); why != "" {
		return r.fail(eventrules.ErrCodeFailed, ch, why)
	}
	if err := os.MkdirAll(r.opt.FilesDir, 0o700); err != nil {
		return r.fail(eventrules.ErrCodeFailed, ch, "The folder for the file could not be made: "+errText(err))
	}
	q, err := eventrules.BuildQuery(r.in, ch, eventrules.QueryOptions{Now: r.be.Now()})
	if err != nil {
		return writeFailure(r.lw, ch, err)
	}
	base := exportName(r.in.Channels, r.be.Now())
	workDir := filepath.Join(r.opt.FilesDir, "evtx-work")
	if err := os.MkdirAll(workDir, 0o700); err != nil {
		return r.fail(eventrules.ErrCodeFailed, ch, "The folder for the file could not be made: "+errText(err))
	}
	defer func() { _ = os.RemoveAll(workDir) }()
	evtx := filepath.Join(workDir, base+".evtx")
	if err := r.be.ExportLog(ch, q, evtx); err != nil {
		return writeFailure(r.lw, ch, err)
	}
	zipName := base + ".zip"
	zipPath := filepath.Join(r.opt.FilesDir, zipName)
	if err := zipTree(zipPath, workDir); err != nil {
		_ = os.Remove(zipPath)
		return r.fail(eventrules.ErrCodeFailed, ch, "The export could not be packed: "+errText(err))
	}
	sum, size, err := fileSHA256(zipPath)
	if err != nil {
		return r.fail(eventrules.ErrCodeFailed, ch, "The packed export could not be read: "+errText(err))
	}
	if size > eventrules.MaxFileBytes {
		_ = os.Remove(zipPath)
		return r.fail(eventrules.ErrCodeFailed, ch, fmt.Sprintf("The export would be %s, over the 64 MiB limit: narrow the time range.", humanBytes(size)))
	}
	if err := r.lw.write(eventrules.FileLine{T: eventrules.LineFile, Kind: eventrules.FileEvtx, Name: zipName, Size: size, SHA256: sum}); err != nil {
		return err
	}
	return r.lw.write(eventrules.End{T: eventrules.LineEnd, Complete: true, StoppedBy: eventrules.StopEnd, Clock: r.be.Now().UTC().Format(time.RFC3339Nano)})
}

// zipTree packs every file under dir into the zip, with the paths relative to
// dir and forward slashes.
func zipTree(dest, dir string) error {
	out, err := os.OpenFile(dest, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600) //nolint:gosec // in the run's own folder
	if err != nil {
		return err
	}
	zw := zip.NewWriter(out)
	werr := filepath.Walk(dir, func(path string, info os.FileInfo, err error) error {
		if err != nil || info.IsDir() {
			return err
		}
		rel, err := filepath.Rel(dir, path)
		if err != nil {
			return err
		}
		w, err := zw.CreateHeader(&zip.FileHeader{Name: filepath.ToSlash(rel), Method: zip.Deflate, Modified: info.ModTime()})
		if err != nil {
			return err
		}
		in, err := os.Open(path) //nolint:gosec // found under the run's own folder
		if err != nil {
			return err
		}
		defer func() { _ = in.Close() }()
		_, err = io.Copy(w, in)
		return err
	})
	if cerr := zw.Close(); werr == nil {
		werr = cerr
	}
	if cerr := out.Close(); werr == nil {
		werr = cerr
	}
	return werr
}

// zipBackup packs a clear's backup into the run's folder for upload, and
// returns its file line; ok is false, with why, when it is not handed back.
func (r *run) zipBackup(backupPath, backupName string) (line eventrules.FileLine, ok bool, why string) {
	if r.opt.FilesDir == "" {
		return line, false, ""
	}
	if err := os.MkdirAll(r.opt.FilesDir, 0o700); err != nil {
		return line, false, "The backup could not be prepared for upload: " + errText(err)
	}
	name := strings.TrimSuffix(backupName, ".evtx") + ".zip"
	dest := filepath.Join(r.opt.FilesDir, name)
	if err := zipOne(dest, backupPath, backupName); err != nil {
		_ = os.Remove(dest)
		return line, false, "The backup could not be packed for upload: " + errText(err)
	}
	sum, size, err := fileSHA256(dest)
	if err != nil {
		return line, false, "The packed backup could not be read: " + errText(err)
	}
	if size > eventrules.MaxFileBytes {
		_ = os.Remove(dest)
		return line, false, fmt.Sprintf("The backup is %s packed, over the 64 MiB limit for upload: it stays on the computer for 30 days.", humanBytes(size))
	}
	return eventrules.FileLine{T: eventrules.LineFile, Kind: eventrules.FileBackup, Name: name, Size: size, SHA256: sum}, true, ""
}

func zipOne(dest, src, nameInZip string) error {
	out, err := os.OpenFile(dest, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600) //nolint:gosec // in the run's own folder
	if err != nil {
		return err
	}
	zw := zip.NewWriter(out)
	w, err := zw.CreateHeader(&zip.FileHeader{Name: nameInZip, Method: zip.Deflate, Modified: time.Now()})
	if err == nil {
		var in *os.File
		if in, err = os.Open(src); err == nil { //nolint:gosec // the backup this run made
			_, err = io.Copy(w, in)
			_ = in.Close()
		}
	}
	if cerr := zw.Close(); err == nil {
		err = cerr
	}
	if cerr := out.Close(); err == nil {
		err = cerr
	}
	return err
}
