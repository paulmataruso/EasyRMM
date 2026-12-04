package grouppolicy

import (
	"fmt"
	"regexp"
	"strconv"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/secedit"
)

// Folder Redirection (ADR-0083 amendment 42). A GPO keeps it in "User\Documents & Settings\fdeploy1.ini", which Microsoft's open
// specification [MS-GPFR] section 2.2.2 describes (Version One): a version section, a "folder redirection" section of GUID=SIDs pairs, and
// one section per GUID and SID with a Flags value (hexadecimal) and the FullPath, ParentFolder, RelativePath and ExcludeFolders keys.
// The file goes through the backup, edit and import path of Security Settings; nothing here writes SYSVOL. The older fdeploy.ini (Version
// Zero, for Windows 2000 and XP) is not touched. Lines this editor does not know are kept as they are.

// AreaRedirection is the Folder Redirection settings of a GPO.
const AreaRedirection = "redirection"

const pathFdeploy = "User/Documents & Settings/fdeploy1.ini"

// Flags of [MS-GPFR] section 2.2.2.2.1.
const (
	flagMove       = 0x1
	flagParent     = 0x2
	flagExclusive  = 0x10
	flagRelocate   = 0x20
	flagNoInherit  = 0x800
	flagFullPath   = 0x1000
	flagLocal      = 0x2000
	flagExcludeSub = 0x4000
	flagsOurs      = flagMove | flagParent | flagExclusive | flagRelocate | flagNoInherit | flagFullPath | flagLocal | flagExcludeSub
)

// RedirectFolder is a well-known user profile folder: the GUID of [MS-GPFR] section 1.9 and its name.
type RedirectFolder struct {
	GUID string `json:"guid"`
	Name string `json:"name"`
}

// RedirectFolders is the table of section 1.9, in the order the console lists it.
var RedirectFolders = []RedirectFolder{
	{"{FDD39AD0-238F-46AF-ADB4-6C85480369C7}", "Documents"},
	{"{B4BFCC3A-DB2C-424C-B029-7FE99A87C641}", "Desktop"},
	{"{33E28130-4E1E-4676-835A-98395C3BC3BB}", "Pictures"},
	{"{4BD8D571-6D19-48D3-BE97-422220080E43}", "Music"},
	{"{18989B1D-99B5-455B-841C-AB7C74E4DDFC}", "Videos"},
	{"{374DE290-123F-4565-9164-39C4925E467B}", "Downloads"},
	{"{1777F761-68AD-4D8A-87BD-30B759FA33DD}", "Favorites"},
	{"{56784854-C6CB-462B-8169-88E350ACB882}", "Contacts"},
	{"{BFB9D5E0-C6A9-404C-B2B2-AE6DB6AF4968}", "Links"},
	{"{4C5C32FF-BB9D-43B0-B5B4-2D72E54EAAA4}", "Saved Games"},
	{"{7D1D3A04-DEBB-4115-95CF-2F29DA2920DA}", "Searches"},
	{"{625B53C3-AB48-4EC1-BA1F-A1EF4146FC19}", "Start Menu"},
	{"{3EB685DB-65F9-4CF6-A03A-E3EF65729F3D}", "AppData (Roaming)"},
}

func folderName(guid string) string {
	for _, f := range RedirectFolders {
		if strings.EqualFold(f.GUID, guid) {
			return f.Name
		}
	}
	return ""
}

// RedirectEntry is the redirection of one folder for the members of one security group.
type RedirectEntry struct {
	Folder     string `json:"folder"`
	FolderName string `json:"folderName"`
	SID        string `json:"sid"`
	// Mode is "path" (redirect to a UNC path), "local" (the default place on the computer), "parent" (follow another folder) or
	// "other" (a combination of flags this editor does not change).
	Mode           string   `json:"mode"`
	FullPath       string   `json:"fullPath"`
	ParentFolder   string   `json:"parentFolder"`
	RelativePath   string   `json:"relativePath"`
	ExcludeFolders []string `json:"excludeFolders"`
	MoveContents   bool     `json:"moveContents"`
	Exclusive      bool     `json:"exclusive"`
	RelocateOnMove bool     `json:"relocateOnMove"`
	Flags          string   `json:"flags"`
}

// RedirectModel is the redirection settings of a GPO as the console shows them.
type RedirectModel struct {
	Versions Versions         `json:"versions"`
	HasFile  bool             `json:"hasFile"`
	Folders  []RedirectFolder `json:"folders"`
	Entries  []RedirectEntry  `json:"entries"`
}

// RedirectEdit is one change: "set" redirects a folder for a group (an existing entry of that folder and group is replaced), "remove" takes
// the entry out.
type RedirectEdit struct {
	Op             string   `json:"op"`
	Folder         string   `json:"folder"`
	SID            string   `json:"sid"`
	Mode           string   `json:"mode,omitempty"`
	FullPath       string   `json:"fullPath,omitempty"`
	ParentFolder   string   `json:"parentFolder,omitempty"`
	RelativePath   string   `json:"relativePath,omitempty"`
	ExcludeFolders []string `json:"excludeFolders,omitempty"`
	MoveContents   bool     `json:"moveContents,omitempty"`
	Exclusive      bool     `json:"exclusive,omitempty"`
	RelocateOnMove bool     `json:"relocateOnMove,omitempty"`
}

var (
	guidRe    = regexp.MustCompile(`^\{[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\}$`)
	sidRe     = regexp.MustCompile(`^S-1-\d{1,10}(-\d{1,10}){1,15}$`)
	uncRe     = regexp.MustCompile(`^\\\\[A-Za-z0-9._-]{1,255}\\[^"<>|*?\r\n\x00]{1,240}$`)
	relPathRe = regexp.MustCompile(`^[^\\"<>|*?\r\n\x00/:][^"<>|*?\r\n\x00/:]{0,200}$`)
)

// An ini file read for editing: its text in sections, every line kept.
type iniLines struct {
	enc      secedit.Encoding
	preamble []string
	sections []*iniSection
}

type iniSection struct {
	name  string
	lines []string
}

func parseIni(b []byte) (*iniLines, error) {
	text, enc, err := secedit.Decode(b)
	if err != nil {
		return nil, err
	}
	f := &iniLines{enc: enc}
	var cur *iniSection
	for _, l := range strings.Split(strings.TrimRight(strings.ReplaceAll(strings.ReplaceAll(text, "\r\n", "\n"), "\r", "\n"), "\n"), "\n") {
		t := strings.TrimSpace(l)
		if strings.HasPrefix(t, "[") && strings.HasSuffix(t, "]") {
			cur = &iniSection{name: t[1 : len(t)-1]}
			f.sections = append(f.sections, cur)
			continue
		}
		if cur == nil {
			f.preamble = append(f.preamble, l)
			continue
		}
		cur.lines = append(cur.lines, l)
	}
	return f, nil
}

func (f *iniLines) bytes() []byte {
	var sb strings.Builder
	for _, l := range f.preamble {
		sb.WriteString(l + "\r\n")
	}
	for _, s := range f.sections {
		sb.WriteString("[" + s.name + "]\r\n")
		for _, l := range s.lines {
			sb.WriteString(l + "\r\n")
		}
	}
	return secedit.Encode(sb.String(), f.enc)
}

func (f *iniLines) find(name string) *iniSection {
	for _, s := range f.sections {
		if strings.EqualFold(s.name, name) {
			return s
		}
	}
	return nil
}

// folderSection is the section of GUID=SIDs pairs. The specification's prose spells it with a space and its example with an underscore.
func (f *iniLines) folderSection() *iniSection {
	if s := f.find("Folder_Redirection"); s != nil {
		return s
	}
	return f.find("Folder Redirection")
}

func kv(line string) (string, string, bool) {
	i := strings.Index(line, "=")
	if i < 0 {
		return "", "", false
	}
	return strings.TrimSpace(line[:i]), strings.TrimSpace(line[i+1:]), true
}

func (s *iniSection) get(key string) (string, bool) {
	for _, l := range s.lines {
		if k, v, ok := kv(l); ok && strings.EqualFold(k, key) {
			return v, true
		}
	}
	return "", false
}

func (s *iniSection) set(key, value string) {
	for i, l := range s.lines {
		if k, _, ok := kv(l); ok && strings.EqualFold(k, key) {
			s.lines[i] = key + "=" + value
			return
		}
	}
	s.lines = append(s.lines, key+"="+value)
}

func (s *iniSection) del(key string) {
	out := s.lines[:0]
	for _, l := range s.lines {
		if k, _, ok := kv(l); ok && strings.EqualFold(k, key) {
			continue
		}
		out = append(out, l)
	}
	s.lines = out
}

func splitSIDs(v string) []string {
	var out []string
	for _, x := range strings.Split(v, ";") {
		if t := strings.TrimSpace(x); t != "" {
			out = append(out, t)
		}
	}
	return out
}

func joinSIDs(s []string) string { return strings.Join(s, ";") + ";" }

func perGUIDName(guid, sid string) string { return strings.ToUpper(guid) + "_" + sid }

func readEntry(f *iniLines, guid, sid string) RedirectEntry {
	e := RedirectEntry{Folder: strings.ToUpper(guid), FolderName: folderName(guid), SID: sid, Mode: "other", ExcludeFolders: []string{}}
	sec := f.find(perGUIDName(guid, sid))
	if sec == nil {
		return e
	}
	raw, _ := sec.get("Flags")
	e.Flags = raw
	n, err := strconv.ParseInt(strings.TrimSpace(raw), 16, 64)
	if err != nil {
		return e
	}
	e.MoveContents, e.Exclusive, e.RelocateOnMove = n&flagMove != 0, n&flagExclusive != 0, n&flagRelocate != 0
	switch {
	case n&flagFullPath != 0:
		e.Mode = "path"
	case n&flagLocal != 0:
		e.Mode = "local"
	case n&flagParent != 0:
		e.Mode = "parent"
	}
	e.FullPath, _ = sec.get("FullPath")
	e.ParentFolder, _ = sec.get("ParentFolder")
	e.RelativePath, _ = sec.get("RelativePath")
	if x, ok := sec.get("ExcludeFolders"); ok {
		e.ExcludeFolders = splitSIDs(x)
	}
	return e
}

// BuildRedirectModel reads the redirection settings from the file of the last backup read.
func BuildRedirectModel(br *BackupRead, files map[string][]byte) (*RedirectModel, error) {
	m := &RedirectModel{Versions: br.Versions, Folders: RedirectFolders, Entries: []RedirectEntry{}}
	b, ok := files[pathFdeploy]
	if !ok {
		return m, nil
	}
	m.HasFile = true
	f, err := parseIni(b)
	if err != nil {
		return nil, fmt.Errorf("the GPO's folder redirection file could not be read")
	}
	if sec := f.folderSection(); sec != nil {
		for _, l := range sec.lines {
			if g, v, ok := kv(l); ok && guidRe.MatchString(g) {
				for _, sid := range splitSIDs(v) {
					m.Entries = append(m.Entries, readEntry(f, g, sid))
				}
			}
		}
	}
	return m, nil
}

func knownGUID(g string) bool { return folderName(g) != "" }

func checkRedirect(e RedirectEdit) error {
	if !guidRe.MatchString(e.Folder) || !sidRe.MatchString(e.SID) {
		return fmt.Errorf("name a folder and the security group's SID")
	}
	if !knownGUID(e.Folder) {
		return fmt.Errorf("%s is not one of the user profile folders of the specification", e.Folder)
	}
	if e.Op == "remove" {
		return nil
	}
	if e.Op != "set" {
		return fmt.Errorf("a change is set or remove")
	}
	switch e.Mode {
	case "path":
		if !uncRe.MatchString(e.FullPath) || len(e.FullPath) > 260 {
			return fmt.Errorf(`the destination is a UNC path such as \\server\share\%%USERNAME%%\Documents`)
		}
	case "local":
	case "parent":
		if !guidRe.MatchString(e.ParentFolder) || !knownGUID(e.ParentFolder) || strings.EqualFold(e.ParentFolder, e.Folder) {
			return fmt.Errorf("the parent is another user profile folder")
		}
		if e.RelativePath != "" && !relPathRe.MatchString(e.RelativePath) {
			return fmt.Errorf("the relative path does not start with a backslash and holds no characters Windows refuses")
		}
	default:
		return fmt.Errorf("redirect to a path, to the local place, or follow a parent folder")
	}
	if len(e.ExcludeFolders) > 12 {
		return fmt.Errorf("at most 12 folders can be excluded")
	}
	for _, x := range e.ExcludeFolders {
		if !guidRe.MatchString(x) || !knownGUID(x) {
			return fmt.Errorf("%q is not a user profile folder", x)
		}
	}
	return nil
}

// newFdeploy is a file for a GPO that has none: the version section the specification's example shows (this form is the one to check on a
// domain: its prose names the key VersionNumber) and an empty redirection section.
func newFdeploy() *iniLines {
	return &iniLines{
		enc: secedit.UTF16LE,
		sections: []*iniSection{
			{name: "version", lines: []string{"version=100"}},
			{name: "Folder_Redirection"},
		},
	}
}

func editRedirection(set *fileSet, edits []RedirectEdit) error {
	if len(edits) == 0 || len(edits) > 40 {
		return fmt.Errorf("a change has from 1 to 40 redirections")
	}
	var f *iniLines
	if b, ok := set.current(pathFdeploy); ok {
		var err error
		if f, err = parseIni(b); err != nil {
			return fmt.Errorf("the GPO's folder redirection file could not be read")
		}
	} else {
		f = newFdeploy()
	}
	sec := f.folderSection()
	if sec == nil {
		sec = &iniSection{name: "Folder_Redirection"}
		f.sections = append(f.sections, sec)
	}
	for _, e := range edits {
		e.Folder = strings.ToUpper(e.Folder)
		e.ParentFolder = strings.ToUpper(e.ParentFolder)
		if err := checkRedirect(e); err != nil {
			return err
		}
		pairIdx, sids := -1, []string(nil)
		for i, l := range sec.lines {
			if g, v, ok := kv(l); ok && strings.EqualFold(g, e.Folder) {
				pairIdx, sids = i, splitSIDs(v)
			}
		}
		at := -1
		for i, s := range sids {
			if s == e.SID {
				at = i
			}
		}
		name := perGUIDName(e.Folder, e.SID)
		if e.Op == "remove" {
			if at < 0 {
				return fmt.Errorf("%s has no redirection for that group", folderName(e.Folder))
			}
			sids = append(sids[:at], sids[at+1:]...)
			if len(sids) == 0 {
				sec.lines = append(sec.lines[:pairIdx], sec.lines[pairIdx+1:]...)
			} else {
				sec.lines[pairIdx] = e.Folder + "=" + joinSIDs(sids)
			}
			out := f.sections[:0]
			for _, s := range f.sections {
				if !strings.EqualFold(s.name, name) {
					out = append(out, s)
				}
			}
			f.sections = out
			continue
		}
		if at < 0 {
			sids = append(sids, e.SID)
			if pairIdx < 0 {
				sec.lines = append(sec.lines, e.Folder+"="+joinSIDs(sids))
			} else {
				sec.lines[pairIdx] = e.Folder + "=" + joinSIDs(sids)
			}
		}
		per := f.find(name)
		if per == nil {
			per = &iniSection{name: name}
			f.sections = append(f.sections, per)
		}
		// Bits this editor does not own are kept; the ones it owns are set from the request.
		var keep int64
		if old, ok := per.get("Flags"); ok {
			if n, err := strconv.ParseInt(old, 16, 64); err == nil {
				keep = n &^ flagsOurs
			}
		}
		flags := keep
		if e.MoveContents {
			flags |= flagMove
		}
		if e.Exclusive {
			flags |= flagExclusive
		}
		if e.RelocateOnMove {
			flags |= flagRelocate
		}
		per.del("FullPath")
		per.del("ParentFolder")
		per.del("RelativePath")
		per.del("ExcludeFolders")
		switch e.Mode {
		case "path":
			flags |= flagFullPath
		case "local":
			flags |= flagLocal
		case "parent":
			flags |= flagParent
		}
		if len(e.ExcludeFolders) > 0 {
			flags |= flagExcludeSub
		}
		per.set("Flags", strings.ToUpper(strconv.FormatInt(flags, 16)))
		switch e.Mode {
		case "path":
			per.set("FullPath", e.FullPath)
		case "parent":
			per.set("ParentFolder", e.ParentFolder)
			if e.RelativePath != "" {
				per.set("RelativePath", e.RelativePath)
			}
		}
		if len(e.ExcludeFolders) > 0 {
			per.set("ExcludeFolders", strings.Join(e.ExcludeFolders, ";"))
		}
	}
	set.put(pathFdeploy, f.bytes())
	return nil
}
