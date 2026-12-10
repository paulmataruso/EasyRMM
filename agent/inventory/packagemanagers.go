package inventory

import (
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// managerFolders are the places the Windows package managers live, so that the
// reading is the same on a test machine as on a computer.
type managerFolders struct {
	// ProgramData and ProgramFiles are the machine's known folders.
	ProgramData, ProgramFiles string
	// ChocolateyInstall is the machine's ChocolateyInstall variable; empty when unset.
	ChocolateyInstall string
}

// managerReportName is the file the "ensure package managers" step leaves in
// %ProgramData%\EasyRMM after it verified winget and Chocolatey (ADR-0112).
const managerReportName = "package-managers.json"

type managerReport struct {
	CheckedAt string `json:"checkedAt"`
	Winget    struct {
		OK      bool   `json:"ok"`
		Version string `json:"version"`
		Reason  string `json:"reason"`
	} `json:"winget"`
	Choco struct {
		OK      bool   `json:"ok"`
		Version string `json:"version"`
		Reason  string `json:"reason"`
	} `json:"choco"`
}

// readManagerReport reads the step's report; nil when there is none or it is
// not one. Its text is the step's own, bounded and cleaned here: a file in
// ProgramData is not trusted to be short.
func readManagerReport(dir string) *managerReport {
	f, err := os.Open(filepath.Join(dir, "EasyRMM", managerReportName)) //nolint:gosec // a fixed name in ProgramData
	if err != nil {
		return nil
	}
	defer func() { _ = f.Close() }()
	b, err := io.ReadAll(io.LimitReader(f, agentproto.PackageManagersFileMax+1))
	if err != nil || len(b) > agentproto.PackageManagersFileMax {
		return nil
	}
	var r managerReport
	if json.Unmarshal(b, &r) != nil {
		return nil
	}
	if _, err := time.Parse(time.RFC3339, r.CheckedAt); err != nil {
		r.CheckedAt = ""
	}
	return &r
}

func isFile(p string) bool {
	st, err := os.Stat(p)
	return err == nil && st.Mode().IsRegular()
}

// wingetProgram finds the newest winget.exe of the App Installer package in
// the machine's WindowsApps folder, "" when there is none. The folder names
// carry the version: Microsoft.DesktopAppInstaller_1.24.25200.0_x64__8wekyb3d8bbwe.
func wingetProgram(programFiles string) string {
	dir := filepath.Join(programFiles, "WindowsApps")
	entries, err := os.ReadDir(dir)
	if err != nil {
		return ""
	}
	type cand struct {
		path  string
		parts []int
	}
	var cands []cand
	for _, e := range entries {
		name := e.Name()
		if !strings.HasPrefix(name, "Microsoft.DesktopAppInstaller_") || !strings.HasSuffix(name, "__8wekyb3d8bbwe") {
			continue
		}
		exe := filepath.Join(dir, name, "winget.exe")
		if !isFile(exe) {
			continue
		}
		ver, _, _ := strings.Cut(strings.TrimPrefix(name, "Microsoft.DesktopAppInstaller_"), "_")
		var parts []int
		for _, p := range strings.Split(ver, ".") {
			n := 0
			for _, r := range p {
				if r < '0' || r > '9' {
					n = -1
					break
				}
				n = n*10 + int(r-'0')
			}
			parts = append(parts, n)
		}
		cands = append(cands, cand{exe, parts})
	}
	if len(cands) == 0 {
		return ""
	}
	sort.Slice(cands, func(i, j int) bool {
		a, b := cands[i].parts, cands[j].parts
		for k := 0; k < len(a) && k < len(b); k++ {
			if a[k] != b[k] {
				return a[k] > b[k]
			}
		}
		return len(a) > len(b)
	})
	return cands[0].path
}

// chocoProgram finds choco.exe where the official installer puts it.
func chocoProgram(f managerFolders) string {
	for _, root := range []string{f.ChocolateyInstall, filepath.Join(f.ProgramData, "chocolatey")} {
		if root == "" {
			continue
		}
		if p := filepath.Join(root, "bin", "choco.exe"); isFile(p) {
			return p
		}
	}
	return ""
}

// managerState combines what is on the computer now with what the step last
// verified. A program that is gone is never OK, whatever the report says; one
// the step has not verified is present but not OK.
func managerState(present bool, ok bool, version, reason string, haveReport bool) agentproto.ManagerState {
	st := agentproto.ManagerState{Present: present}
	reason = lineOf(reason, agentproto.MaxManagerText)
	switch {
	case !present:
		st.Reason = reason
		if st.Reason == "" || ok {
			st.Reason = "Not installed."
		}
	case !haveReport:
		st.Reason = "Installed, not checked yet."
	case ok:
		st.OK, st.Version = true, clipVersion(version)
	default:
		st.Version = clipVersion(version)
		st.Reason = reason
		if st.Reason == "" {
			st.Reason = "Installed, but it did not work when it was checked."
		}
	}
	return st
}

func clipVersion(v string) string { return lineOf(v, 64) }

// lineOf makes text from a file one printable line of at most max bytes, cut
// on a character boundary.
func lineOf(s string, max int) string {
	s = strings.ToValidUTF8(s, "")
	s = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return ' '
		}
		return r
	}, s)
	s = strings.Join(strings.Fields(s), " ")
	if len(s) > max {
		s = s[:max]
		for !utf8.ValidString(s) {
			s = s[:len(s)-1]
		}
	}
	return s
}

// readPackageManagers reports winget and Chocolatey (ADR-0112): present from
// the files on the computer, working from the step's own report. It starts no
// program: the step runs them, where a check that only administrators can
// change them is made first.
func readPackageManagers(f managerFolders) *agentproto.PackageManagers {
	rep := readManagerReport(f.ProgramData)
	var out agentproto.PackageManagers
	var w, c managerReport
	if rep != nil {
		w, c = *rep, *rep
		out.CheckedAt = rep.CheckedAt
	}
	out.Winget = managerState(wingetProgram(f.ProgramFiles) != "", w.Winget.OK, w.Winget.Version, w.Winget.Reason, rep != nil)
	out.Choco = managerState(chocoProgram(f) != "", c.Choco.OK, c.Choco.Version, c.Choco.Reason, rep != nil)
	return &out
}
