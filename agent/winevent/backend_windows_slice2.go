//go:build windows

package winevent

import (
	"os"
	"path/filepath"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"

	"github.com/paulmataruso/easyrmm/internal/eventrules"
)

// Archived logs and exports (ADR-0068, Archived logs and Export).

const (
	evtExportLogChannelPath = 1
	evtExportLogFilePath    = 2
	evtExportLogTolerate    = 0x1000
)

// archivePath is the file of an archived log: its name in the computer's log
// folder with the extension. Only a name the rules accept and a file that is
// there; a query never names another path.
func archivePath(name string) (string, error) {
	if !eventrules.ValidArchiveName(name) {
		return "", ErrNotFound
	}
	p := filepath.Join(logsDir(), name+".evtx")
	if filepath.Dir(p) != filepath.Clean(logsDir()) {
		return "", ErrNotFound
	}
	if st, err := os.Stat(p); err != nil || !st.Mode().IsRegular() {
		return "", ErrNotFound
	}
	return p, nil
}

// Archives lists the Archive-*.evtx files Windows wrote in the log folder.
func (b *winBackend) Archives() ([]ArchiveInfo, error) {
	entries, err := os.ReadDir(logsDir())
	if err != nil {
		return nil, mapErr(err)
	}
	var out []ArchiveInfo
	for _, e := range entries {
		n := e.Name()
		if e.IsDir() || !strings.HasSuffix(strings.ToLower(n), ".evtx") {
			continue
		}
		name := n[:len(n)-len(".evtx")]
		if !eventrules.ValidArchiveName(name) {
			continue
		}
		if info, err := e.Info(); err == nil {
			out = append(out, ArchiveInfo{Name: name, Size: info.Size(), Modified: info.ModTime()})
		}
	}
	return out, nil
}

// FreeAt is the free space of the volume a folder is on; the folder is made
// first so that its volume can be asked.
func (b *winBackend) FreeAt(dir string) (uint64, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return 0, err
	}
	p, err := windows.UTF16PtrFromString(dir)
	if err != nil {
		return 0, err
	}
	var free, total, totalFree uint64
	if err := windows.GetDiskFreeSpaceEx(p, &free, &total, &totalFree); err != nil {
		return 0, err
	}
	return free, nil
}

// ExportLog is EvtExportLog of a structured query into an .evtx file, then
// EvtArchiveExportedLog, which writes the messages' metadata in a folder
// beside it so that the file can be read on another computer.
func (b *winBackend) ExportLog(channel, queryXML, path string) error {
	src, flags := channel, uintptr(evtExportLogChannelPath|evtExportLogTolerate)
	if eventrules.IsArchive(channel) {
		p, err := archivePath(channel)
		if err != nil {
			return err
		}
		src, flags = p, evtExportLogFilePath|evtExportLogTolerate
		queryXML = strings.ReplaceAll(queryXML, `Path="`+xmlAttr(channel)+`"`, `Path="file://`+xmlAttr(p)+`"`)
	}
	ps, err := u16(src)
	if err != nil {
		return err
	}
	q, err := u16(queryXML)
	if err != nil {
		return err
	}
	t, err := u16(path)
	if err != nil {
		return err
	}
	if _, err := call(procEvtExportLog, 0, uintptr(unsafe.Pointer(ps)), uintptr(unsafe.Pointer(q)), uintptr(unsafe.Pointer(t)), flags); err != nil { //nolint:gosec // wide strings of this call
		return mapErr(err)
	}
	// The messages' metadata: failing to write it leaves a valid .evtx whose
	// messages cannot be shown elsewhere, so it is not an error of the export.
	_, _ = call(procEvtArchiveExportedLog, 0, uintptr(unsafe.Pointer(t)), englishUS, 0) //nolint:gosec // a wide string of this call
	return nil
}
