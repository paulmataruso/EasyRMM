package grouppolicy

import (
	"archive/zip"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"regexp"
	"sort"
	"strings"
	"unicode/utf8"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/admx"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/gpp"
	"github.com/paulmataruso/easyrmm/server/internal/secedit"
)

// Editing the files of a GPO that no cmdlet edits (ADR-0083 section 4): the controller backs the GPO up (Backup-GPO), the server reads
// the files from that copy, changes them with typed edits, and sends back one zip of the files that change. The controller puts them in
// a fresh copy, checks the GPO has not moved, and imports it (Import-GPO). This file builds the edit; the winmod scripts do the rest.

// Areas an edit can be for.
const (
	AreaSecurity = "security"
	AreaAudit    = "audit"
	AreaScripts  = "scripts"
	// AreaPreferences is the Group Policy Preferences files of a GPO.
	AreaPreferences = "preferences"
)

const (
	pathGptTmpl = "Machine/Microsoft/Windows NT/SecEdit/GptTmpl.inf"
	pathAudit   = "Machine/Microsoft/Windows NT/Audit/audit.csv"
	// EditChunks is how many pieces an edit's zip travels in; its zip is at most EditChunks*ChunkChars/4*3 bytes.
	EditChunks = 6
	maxPayload = EditChunks * ChunkChars / 4 * 3
	// MaxDiffLines bounds the lines of a plan's diff that are shown and kept.
	MaxDiffLines = 400
)

// GroupEdit changes a restricted group.
type GroupEdit struct {
	Group       string   `json:"group"`
	Remove      bool     `json:"remove,omitempty"`
	Members     []string `json:"members"`
	MemberOf    []string `json:"memberOf"`
	HasMembers  bool     `json:"hasMembers"`
	HasMemberOf bool     `json:"hasMemberOf"`
}

// ServiceEdit changes a service's startup mode.
type ServiceEdit struct {
	Name    string `json:"name"`
	Startup int    `json:"startup"`
	Remove  bool   `json:"remove,omitempty"`
}

// PermEdit changes the permissions of a registry key or file.
type PermEdit struct {
	secedit.Permission
	Remove bool `json:"remove,omitempty"`
}

// SecurityEdit is a set of typed changes to GptTmpl.inf.
type SecurityEdit struct {
	Settings    []secedit.Op  `json:"settings,omitempty"`
	Groups      []GroupEdit   `json:"groups,omitempty"`
	Services    []ServiceEdit `json:"services,omitempty"`
	Permissions []PermEdit    `json:"permissions,omitempty"`
}

// AuditEdit sets a subcategory (Value 0 to 3), or removes it when Value is nil.
type AuditEdit struct {
	GUID  string `json:"guid"`
	Value *int   `json:"value"`
}

// ScriptItem is one script of a list. Body is the script's text for one kept in the GPO: nil leaves the file as it is.
type ScriptItem struct {
	Cmd        string  `json:"cmd"`
	Params     string  `json:"params"`
	PowerShell bool    `json:"powershell"`
	Body       *string `json:"body,omitempty"`
}

// ScriptsEdit replaces the scripts of one kind, in the order given.
type ScriptsEdit struct {
	Kind    string       `json:"kind"`
	Entries []ScriptItem `json:"entries"`
}

// EditRequest is a typed change to one area of a GPO.
type EditRequest struct {
	GPOID    string        `json:"gpoId"`
	Area     string        `json:"area"`
	Security *SecurityEdit `json:"security,omitempty"`
	Audit    []AuditEdit   `json:"audit,omitempty"`
	Scripts  []ScriptsEdit `json:"scripts,omitempty"`
	// Preferences changes items in existing preference files.
	Preferences []PrefFileEdit `json:"preferences,omitempty"`
	// Firewall changes the firewall rules in the GPO's Registry.pol (the import route, firewall_import.go).
	Firewall []FwRuleEdit `json:"firewall,omitempty"`
	// Redirection changes Folder Redirection in the GPO's fdeploy1.ini (redirect.go).
	Redirection []RedirectEdit `json:"redirection,omitempty"`
}

// PrefOp is one change to an item of a preference file: "update" (name, properties, enabled or disabled, filters), "remove", "duplicate"
// (a copy after the item, which is how an item is added) or "move" (Delta -1 or 1).
type PrefOp struct {
	Op       string        `json:"op"`
	UID      string        `json:"uid"`
	Name     string        `json:"name,omitempty"`
	Set      []gpp.Attr    `json:"set,omitempty"`
	Unset    []string      `json:"unset,omitempty"`
	Disabled *bool         `json:"disabled,omitempty"`
	Filters  *[]gpp.Filter `json:"filters,omitempty"`
	Delta    int           `json:"delta,omitempty"`
	// Kind is the inner element of an "add" (Drive, SharedPrinter, ...): a new item, with the class identifiers of MS-GPPREF.
	Kind string `json:"kind,omitempty"`
	// Nested is the elements inside the item's Properties (a task's triggers, a TaskV2's task); on an "update" a non-nil list replaces
	// them. ItemAttrs sets attributes of the item itself (image, desc, userContext, removePolicy, bypassErrors).
	Nested    *[]gpp.XML `json:"nested,omitempty"`
	ItemAttrs []gpp.Attr `json:"itemAttrs,omitempty"`
}

// PrefFileEdit is the changes to one preference file, named by its path under the GPO's tree.
type PrefFileEdit struct {
	File string   `json:"file"`
	Ops  []PrefOp `json:"ops"`
}

// DiffLine is a line a plan adds or removes, in a file.
type DiffLine struct {
	File string `json:"file"`
	Op   string `json:"op"` // "+" or "-"
	Text string `json:"text"`
}

// manifestFile is one file of the payload: its path under the GPO's tree, the hash it had when it was read (empty if it was not
// there), and whether it is deleted.
type manifestFile struct {
	Path   string `json:"path"`
	Base   string `json:"base"`
	Delete bool   `json:"delete,omitempty"`
}

// EditOutput is a built edit: the zip, a summary and the diff.
type EditOutput struct {
	Zip     []byte
	SHA256  string
	Summary string
	Diff    []DiffLine
	Files   []string
}

type fileSet struct {
	orig    map[string][]byte
	changed map[string][]byte
	deleted map[string]bool
}

func newFileSet(orig map[string][]byte) *fileSet {
	return &fileSet{orig: orig, changed: map[string][]byte{}, deleted: map[string]bool{}}
}

func (s *fileSet) current(path string) ([]byte, bool) {
	if s.deleted[path] {
		return nil, false
	}
	if b, ok := s.changed[path]; ok {
		return b, true
	}
	b, ok := s.orig[path]
	return b, ok
}

func (s *fileSet) put(path string, b []byte) { delete(s.deleted, path); s.changed[path] = b }
func (s *fileSet) remove(path string)        { delete(s.changed, path); s.deleted[path] = true }

func sum(b []byte) string { h := sha256.Sum256(b); return hex.EncodeToString(h[:]) }

func bad(msg string) error { return apperr.Invalid("edit", msg) }

// BuildEdit applies a typed request to the files read from a GPO and builds the payload for the controller. files are keyed by their path
// under the GPO's tree. It changes nothing but its own copy, and says so if the request changes nothing.
func BuildEdit(req EditRequest, files map[string][]byte) (*EditOutput, error) {
	set := newFileSet(files)
	var err error
	switch req.Area {
	case AreaSecurity:
		if req.Security == nil {
			return nil, bad("Say what to change.")
		}
		err = editSecurity(set, *req.Security)
	case AreaAudit:
		err = editAudit(set, req.Audit)
	case AreaScripts:
		err = editScripts(set, req.Scripts)
	case AreaPreferences:
		err = editPreferences(set, req.Preferences)
	case AreaFirewall:
		err = editFirewall(set, req.Firewall)
	case AreaRedirection:
		err = editRedirection(set, req.Redirection)
	default:
		return nil, bad("Choose security, audit, scripts, preferences, firewall or redirection.")
	}
	if err != nil {
		return nil, bad(err.Error())
	}
	var manifest []manifestFile
	var paths []string
	for p := range set.changed {
		if !bytes.Equal(set.changed[p], files[p]) || !has(files, p) {
			paths = append(paths, p)
		}
	}
	for p := range set.deleted {
		if has(files, p) {
			paths = append(paths, p)
		}
	}
	sort.Strings(paths)
	if len(paths) == 0 {
		return nil, bad("That changes nothing.")
	}
	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	var diff []DiffLine
	for _, p := range paths {
		m := manifestFile{Path: p}
		if b, ok := files[p]; ok {
			m.Base = sum(b)
		}
		if set.deleted[p] {
			m.Delete = true
		} else {
			w, err := zw.Create("files/" + p)
			if err != nil {
				return nil, err
			}
			if _, err := w.Write(set.changed[p]); err != nil {
				return nil, err
			}
		}
		manifest = append(manifest, m)
		diff = append(diff, diffFile(p, files[p], set.changed[p], set.deleted[p])...)
	}
	mj, err := json.Marshal(struct {
		Files []manifestFile `json:"files"`
	}{manifest})
	if err != nil {
		return nil, err
	}
	w, err := zw.Create("manifest.json")
	if err != nil {
		return nil, err
	}
	if _, err := w.Write(mj); err != nil {
		return nil, err
	}
	if err := zw.Close(); err != nil {
		return nil, err
	}
	if buf.Len() > maxPayload {
		return nil, bad("This change is too large to send. Change fewer things at a time.")
	}
	if len(diff) > MaxDiffLines {
		diff = append(diff[:MaxDiffLines], DiffLine{Op: "…", Text: "More lines changed than are shown."})
	}
	return &EditOutput{Zip: buf.Bytes(), SHA256: sum(buf.Bytes()), Summary: fmt.Sprintf("%d file(s) change: %s", len(paths), strings.Join(paths, ", ")), Diff: diff, Files: paths}, nil
}

func has(m map[string][]byte, k string) bool { _, ok := m[k]; return ok }

// diffFile lists the lines that differ between two versions of a file, as a set difference: enough to review a settings change.
func diffFile(path string, before, after []byte, deleted bool) []DiffLine {
	lines := func(b []byte) []string {
		// A registry policy file is binary (UTF-16 text with NULs, which the database cannot keep in the plan's JSON): it is listed
		// as one line per entry.
		if strings.HasSuffix(strings.ToLower(path), ".pol") {
			entries, err := admx.ParsePol(b)
			if err != nil {
				return []string{"(binary file)"}
			}
			out := make([]string, 0, len(entries))
			for _, e := range entries {
				out = append(out, strings.ReplaceAll(fmt.Sprintf("%s\\%s = %s", e.Key, e.Value, e.Text()), "\x00", "?"))
			}
			return out
		}
		text, _, err := secedit.Decode(b)
		if err != nil || strings.ContainsRune(text, 0) {
			return []string{"(binary file)"}
		}
		var out []string
		for _, l := range strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n") {
			if t := strings.TrimSpace(l); t != "" {
				out = append(out, t)
			}
		}
		return out
	}
	var old, now []string
	if before != nil {
		old = lines(before)
	}
	if !deleted && after != nil {
		now = lines(after)
	}
	count := func(l []string) map[string]int {
		m := map[string]int{}
		for _, x := range l {
			m[x]++
		}
		return m
	}
	co, cn := count(old), count(now)
	var out []DiffLine
	for _, l := range old {
		if cn[l] > 0 {
			cn[l]--
			continue
		}
		out = append(out, DiffLine{File: path, Op: "-", Text: l})
	}
	for _, l := range now {
		if co[l] > 0 {
			co[l]--
			continue
		}
		out = append(out, DiffLine{File: path, Op: "+", Text: l})
	}
	return out
}

func editSecurity(set *fileSet, e SecurityEdit) error {
	f := secedit.NewINF()
	if b, ok := set.current(pathGptTmpl); ok {
		var err error
		if f, err = secedit.ParseINF(b); err != nil {
			return fmt.Errorf("the GPO's GptTmpl.inf could not be read: %w", err)
		}
	}
	if len(e.Settings)+len(e.Groups)+len(e.Services)+len(e.Permissions) == 0 || len(e.Settings) > 200 || len(e.Groups) > 50 || len(e.Services) > 100 || len(e.Permissions) > 100 {
		return fmt.Errorf("a change has from 1 to 200 parts")
	}
	if err := secedit.Apply(f, e.Settings); err != nil {
		return err
	}
	for _, g := range e.Groups {
		if g.Remove {
			f.RemoveRestrictedGroup(g.Group)
		} else if err := f.SetRestrictedGroup(g.Group, g.Members, g.MemberOf, g.HasMembers, g.HasMemberOf); err != nil {
			return err
		}
	}
	for _, s := range e.Services {
		if s.Remove {
			f.RemoveService(s.Name)
		} else if err := f.SetService(s.Name, s.Startup); err != nil {
			return err
		}
	}
	for _, p := range e.Permissions {
		if p.Remove {
			f.RemovePermission(p.Kind, p.Path)
		} else if err := f.SetPermission(p.Permission); err != nil {
			return err
		}
	}
	set.put(pathGptTmpl, f.Bytes())
	return nil
}

func editAudit(set *fileSet, edits []AuditEdit) error {
	if len(edits) == 0 || len(edits) > len(secedit.AuditSubcategories) {
		return fmt.Errorf("a change has from 1 to %d subcategories", len(secedit.AuditSubcategories))
	}
	a := secedit.NewAudit()
	if b, ok := set.current(pathAudit); ok {
		var err error
		if a, err = secedit.ParseAudit(b); err != nil {
			return fmt.Errorf("the GPO's audit.csv could not be read: %w", err)
		}
	}
	for _, e := range edits {
		if e.Value == nil {
			a.Remove(e.GUID)
		} else if err := a.Set(e.GUID, *e.Value); err != nil {
			return err
		}
	}
	set.put(pathAudit, a.Bytes())
	return nil
}

func scriptsPath(kind, file string) string {
	return secedit.SideOf(kind) + "/Scripts/" + file
}

func editScripts(set *fileSet, edits []ScriptsEdit) error {
	if len(edits) == 0 || len(edits) > 4 {
		return fmt.Errorf("a change has from 1 to 4 kinds of script")
	}
	seen := map[string]bool{}
	for _, ed := range edits {
		if secedit.SideOf(ed.Kind) == "" || seen[ed.Kind] {
			return fmt.Errorf("a script is a Startup, Shutdown, Logon or Logoff script, once")
		}
		seen[ed.Kind] = true
		if len(ed.Entries) > secedit.MaxScripts {
			return fmt.Errorf("at most %d scripts", secedit.MaxScripts)
		}
		var cmd, ps []secedit.ScriptEntry
		keep := map[string]bool{}
		for _, it := range ed.Entries {
			e := secedit.ScriptEntry{Cmd: it.Cmd, Params: it.Params}
			if msg := secedit.CheckEntry(e); msg != "" {
				return fmt.Errorf("%s", msg)
			}
			if it.PowerShell {
				ps = append(ps, e)
			} else {
				cmd = append(cmd, e)
			}
			if !secedit.InGPO(it.Cmd) {
				continue
			}
			path := scriptsPath(ed.Kind, ed.Kind+"/"+it.Cmd)
			keep[path] = true
			switch {
			case it.Body != nil:
				body := *it.Body
				if len(body) > secedit.MaxScriptBody || strings.ContainsRune(body, 0) || !utf8.ValidString(body) {
					return fmt.Errorf("%s: a script is text of at most %d bytes", it.Cmd, secedit.MaxScriptBody)
				}
				b := []byte(body)
				if !isASCII(body) {
					b = append([]byte{0xEF, 0xBB, 0xBF}, b...)
				}
				set.put(path, b)
			default:
				if _, ok := set.current(path); !ok {
					return fmt.Errorf("%s: this script is not in the GPO yet, so give its text", it.Cmd)
				}
			}
		}
		for _, ini := range []struct {
			file    string
			entries []secedit.ScriptEntry
		}{{"scripts.ini", cmd}, {"psscripts.ini", ps}} {
			path := scriptsPath(ed.Kind, ini.file)
			var f *secedit.INF
			if b, ok := set.current(path); ok {
				var err error
				if f, err = secedit.ParseINF(b); err != nil {
					return fmt.Errorf("%s could not be read: %w", ini.file, err)
				}
			} else if len(ini.entries) == 0 {
				continue
			} else {
				f = &secedit.INF{Enc: secedit.UTF16LE}
			}
			// Files this kind kept before and no longer lists are removed with their entry.
			for _, old := range f.ScriptList(ed.Kind) {
				if secedit.InGPO(old.Cmd) {
					p := scriptsPath(ed.Kind, ed.Kind+"/"+old.Cmd)
					if _, ok := set.orig[p]; ok && !keep[p] {
						set.remove(p)
					}
				}
			}
			if err := f.SetScriptList(ed.Kind, ini.entries); err != nil {
				return err
			}
			set.put(path, f.Bytes())
		}
	}
	return nil
}

func isASCII(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] >= 0x80 {
			return false
		}
	}
	return true
}

// PrefPathRe is a preference file's path under the GPO's tree: a side, Preferences, a group folder and the group's XML file.
var PrefPathRe = regexp.MustCompile(`^(Machine|User)/Preferences/[A-Za-z]{3,30}/[A-Za-z]{3,30}\.xml$`)

func editPreferences(set *fileSet, edits []PrefFileEdit) error {
	if len(edits) == 0 || len(edits) > 20 {
		return fmt.Errorf("a change has from 1 to 20 preference files")
	}
	seen := map[string]bool{}
	for _, fe := range edits {
		if !PrefPathRe.MatchString(fe.File) || seen[fe.File] {
			return fmt.Errorf("%q is not a preference file of this GPO, or is named twice", fe.File)
		}
		seen[fe.File] = true
		b, ok := set.current(fe.File)
		var f *gpp.File
		var err error
		if !ok {
			// Import-GPO takes from a backup only the files its Backup.xml lists, so a preference file made here is dropped (found on a test
			// domain, ADR-0083 amendment 44): the first item of a type is made in the Group Policy Management Console.
			return fmt.Errorf("%s is not in this GPO. EasyRMM cannot make the first file of a type, because an import ignores it. Make the first item in the Group Policy Management Console", fe.File)
		}
		if f, err = gpp.Parse(b); err != nil {
			return fmt.Errorf("%s could not be read: %w", fe.File, err)
		}
		if len(fe.Ops) == 0 || len(fe.Ops) > 100 {
			return fmt.Errorf("a file takes from 1 to 100 changes")
		}
		for _, op := range fe.Ops {
			switch op.Op {
			case "update":
				err = f.Update(op.UID, op.Name, op.Set, op.Unset, op.Disabled, op.Filters)
				if err == nil && (op.Nested != nil || len(op.ItemAttrs) > 0) {
					err = updateNested(f, op)
				}
			case "remove":
				err = f.Remove(op.UID)
			case "duplicate":
				err = f.Duplicate(op.UID, "{"+strings.ToUpper(uuid.NewString())+"}", op.Name)
			case "move":
				err = f.Move(op.UID, op.Delta)
			case "add":
				var fl []gpp.Filter
				if op.Filters != nil {
					fl = *op.Filters
				}
				var nested []gpp.XML
				if op.Nested != nil {
					nested = *op.Nested
				}
				err = f.AddNested(op.Kind, "{"+strings.ToUpper(uuid.NewString())+"}", op.Name, op.ItemAttrs, op.Set, nested, op.Disabled != nil && *op.Disabled, fl)
			default:
				err = fmt.Errorf("a change is update, remove, duplicate, move or add")
			}
			if err != nil {
				return fmt.Errorf("%s: %w", fe.File, err)
			}
		}
		set.put(fe.File, f.Bytes())
	}
	return nil
}

// updateNested applies the nested part of an "update": a new tree for the Properties element (when one is sent) and the item's own
// attributes. A request that sends only attributes keeps the tree the item has.
func updateNested(f *gpp.File, op PrefOp) error {
	if op.Nested != nil {
		return f.SetNested(op.UID, op.ItemAttrs, *op.Nested)
	}
	for _, it := range f.Items() {
		if strings.EqualFold(it.UID, op.UID) {
			return f.SetNested(op.UID, op.ItemAttrs, it.Nested)
		}
	}
	return fmt.Errorf("the file has no item %s", op.UID)
}
