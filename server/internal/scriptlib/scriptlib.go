// Package scriptlib is the script library that ships with EasyRMM
// (ADR-0094): scripts for everyday administration that every installation
// has in its Scripts module without anyone writing them.
//
// The scripts are files under library/, one folder per platform and
// category, each folder with an index.json that describes its scripts. They
// are compiled into the server and written to the scripts table when the
// server starts (jobs.SyncBuiltinScripts in jobs/builtin_scripts.go, which
// app.Run calls with Scripts()). Nothing here runs a script: a built-in
// script is run like any other, by a signed job.
package scriptlib

import (
	"embed"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"path"
	"regexp"
	"slices"
	"sort"
	"strings"
	"unicode/utf8"
)

//go:embed library
var files embed.FS

// Platforms a built-in script is written for, which are the folders under
// library/.
const (
	Windows = "windows"
	Linux   = "linux"
)

// What a script does to the computer it runs on.
const (
	// EffectRead reports and changes nothing.
	EffectRead = "read"
	// EffectCheck reports, changes nothing, and fails (exit code 1) when
	// what it looks at is not as it should be.
	EffectCheck = "check"
	// EffectChange changes the computer.
	EffectChange = "change"
)

// Categories are the library's sections, in the order the console lists
// them. A script's category is one of these.
var Categories = []string{
	"System information",
	"Hardware",
	"Disk and storage",
	"Network",
	"Users and sessions",
	"Security",
	"Software",
	"Updates and servicing",
	"Services and processes",
	"Printing",
	"Power and restart",
	"Maintenance and repair",
	"Logs and diagnostics",
	"Domain and directory",
	"Server roles",
}

// Limits of a built-in script, within those of any script (package jobs).
const (
	MaxName        = 80
	MaxDescription = 2000
	MaxBody        = 64 << 10
	MinTimeout     = 10
	MaxTimeout     = 4 * 60 * 60
)

// Argument is one argument a script takes.
type Argument struct {
	// Name is the parameter's name as the script declares it, without the
	// dash: "Days".
	Name string `json:"name"`
	// Value says what to type: "number of days", "a host name".
	Value string `json:"value"`
	// Default is what the script uses without the argument, "" when the
	// argument is required.
	Default string `json:"default,omitempty"`
	// Required marks an argument the script cannot run without.
	Required bool `json:"required,omitempty"`
	// Switch marks an argument that takes no value: "WhatIf".
	Switch bool `json:"switch,omitempty"`
	// Description says what it is for, as a sentence.
	Description string `json:"description"`
}

// Entry describes one script, as an index.json lists it.
type Entry struct {
	// Key names the script for good: "win.disk.space-report". A script
	// keeps its key when its name, text or folder changes, and a key is
	// never given to another script, so that an installation's row, and
	// the favorites and history that point at it, stay with it.
	Key string `json:"key"`
	// File is the script's file in the same folder.
	File string `json:"file"`
	// Name is what the console lists it as.
	Name     string `json:"name"`
	Category string `json:"category"`
	// Shell is the interpreter: powershell or cmd on Windows; bash, sh or
	// python3 on Linux.
	Shell          string `json:"shell"`
	TimeoutSeconds int    `json:"timeoutSeconds"`
	Effect         string `json:"effect"`
	// Summary says what the script does, in one or two sentences.
	Summary string `json:"summary"`
	// Changes says what a script of EffectChange changes, completing
	// "Changes the computer: ".
	Changes string `json:"changes,omitempty"`
	// FailsWhen says when a script of EffectCheck fails, completing "The
	// run fails (exit code 1) when ".
	FailsWhen string `json:"failsWhen,omitempty"`
	// Requires says what the computer must have or be, when not every
	// computer of the platform does: "A domain controller."
	Requires string `json:"requires,omitempty"`
	// DryRun says the script takes -WhatIf (PowerShell) or --dry-run
	// (Linux) and then only says what it would do.
	DryRun    bool       `json:"dryRun,omitempty"`
	Arguments []Argument `json:"arguments,omitempty"`
	// Notes are anything else the person running it should know.
	Notes string `json:"notes,omitempty"`
}

// Script is a built-in script ready for the scripts table.
type Script struct {
	Entry
	Platform string
	// Description is what the console shows: the summary, what the script
	// changes or checks, what it needs and its arguments.
	Description string
	// Body is the script's text.
	Body string
}

// Scripts returns every built-in script, by key. The library is checked
// when the package's tests run; a library that does not load is a build
// that must not ship, so this panics on one.
func Scripts() []Script {
	out, err := load(files, "library")
	if err != nil {
		panic("scriptlib: the built-in library does not load: " + err.Error())
	}
	return out
}

var (
	keyPattern  = regexp.MustCompile(`^(win|linux)\.[a-z0-9]+(?:-[a-z0-9]+)*\.[a-z0-9]+(?:-[a-z0-9]+)*$`)
	filePattern = regexp.MustCompile(`^[a-z0-9]+(?:-[a-z0-9]+)*\.(ps1|cmd|sh|py)$`)
	argPattern  = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9]*$`)
)

// shells are the interpreters a platform's built-in scripts may use, with
// the file extension each takes. PowerShell 7 is left out: not every
// computer has it, and Windows PowerShell 5.1 is on all of them.
var shells = map[string]map[string]string{
	Windows: {"powershell": "ps1", "cmd": "cmd"},
	Linux:   {"bash": "sh", "sh": "sh", "python3": "py"},
}

// load reads the library below root: root/<platform>/<category folder>/
// with an index.json and the scripts it lists.
func load(fsys fs.FS, root string) ([]Script, error) {
	var out []Script
	keys := map[string]string{}
	names := map[string]string{}
	for _, platform := range []string{Windows, Linux} {
		folders, err := fs.ReadDir(fsys, path.Join(root, platform))
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return nil, err
		}
		for _, folder := range folders {
			dir := path.Join(root, platform, folder.Name())
			if !folder.IsDir() {
				return nil, fmt.Errorf("%s: only folders belong beside the platform's categories", dir)
			}
			scripts, err := loadFolder(fsys, dir, platform)
			if err != nil {
				return nil, err
			}
			for _, s := range scripts {
				where := path.Join(dir, s.File)
				if other, dup := keys[s.Key]; dup {
					return nil, fmt.Errorf("%s: the key %q is also %s's", where, s.Key, other)
				}
				keys[s.Key] = where
				name := platform + "\x00" + strings.ToLower(s.Name)
				if other, dup := names[name]; dup {
					return nil, fmt.Errorf("%s: the name %q is also %s's", where, s.Name, other)
				}
				names[name] = where
				out = append(out, s)
			}
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Key < out[j].Key })
	return out, nil
}

func loadFolder(fsys fs.FS, dir, platform string) ([]Script, error) {
	raw, err := fs.ReadFile(fsys, path.Join(dir, "index.json"))
	if err != nil {
		return nil, fmt.Errorf("%s: every folder of the library has an index.json: %w", dir, err)
	}
	var entries []Entry
	dec := json.NewDecoder(strings.NewReader(string(raw)))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&entries); err != nil {
		return nil, fmt.Errorf("%s/index.json: %w", dir, err)
	}
	listed := map[string]bool{"index.json": true}
	var out []Script
	for _, e := range entries {
		where := path.Join(dir, e.File)
		if !filePattern.MatchString(e.File) {
			return nil, fmt.Errorf("%s: a script's file is lower-case words joined by dashes, with .ps1, .cmd, .sh or .py", where)
		}
		if listed[e.File] {
			return nil, fmt.Errorf("%s is listed twice", where)
		}
		listed[e.File] = true
		body, err := fs.ReadFile(fsys, where)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", where, err)
		}
		s := Script{Entry: e, Platform: platform, Body: string(body)}
		if err := s.check(); err != nil {
			return nil, fmt.Errorf("%s: %w", where, err)
		}
		s.Description = s.describe()
		if n := utf8.RuneCountInString(s.Description); n > MaxDescription {
			return nil, fmt.Errorf("%s: its description comes to %d characters; the console takes %d", where, n, MaxDescription)
		}
		out = append(out, s)
	}
	all, err := fs.ReadDir(fsys, dir)
	if err != nil {
		return nil, err
	}
	for _, f := range all {
		if !listed[f.Name()] {
			return nil, fmt.Errorf("%s is not in the folder's index.json", path.Join(dir, f.Name()))
		}
	}
	return out, nil
}

// check holds an entry and its script to the library's rules.
func (s *Script) check() error {
	prefix := map[string]string{Windows: "win.", Linux: "linux."}[s.Platform]
	switch {
	case !keyPattern.MatchString(s.Key) || !strings.HasPrefix(s.Key, prefix):
		return fmt.Errorf("the key %q is not %s<area>.<name> in lower-case words joined by dashes", s.Key, prefix)
	case strings.TrimSpace(s.Name) != s.Name || s.Name == "" || utf8.RuneCountInString(s.Name) > MaxName:
		return fmt.Errorf("the name %q must be 1 to %d characters without spaces around it", s.Name, MaxName)
	case !slices.Contains(Categories, s.Category):
		return fmt.Errorf("the category %q is not one of the library's", s.Category)
	case shells[s.Platform][s.Shell] == "":
		return fmt.Errorf("the shell %q is not one the library uses on %s", s.Shell, s.Platform)
	case !strings.HasSuffix(s.File, "."+shells[s.Platform][s.Shell]):
		return fmt.Errorf("a %s script's file ends in .%s", s.Shell, shells[s.Platform][s.Shell])
	case s.TimeoutSeconds < MinTimeout || s.TimeoutSeconds > MaxTimeout:
		return fmt.Errorf("the timeout of %d seconds is not between %d and %d", s.TimeoutSeconds, MinTimeout, MaxTimeout)
	case !sentence(s.Summary):
		return errors.New("the summary must be one or more sentences, each ending in a full stop")
	}
	switch s.Effect {
	case EffectRead:
		if s.Changes != "" || s.FailsWhen != "" || s.DryRun {
			return errors.New("a script that only reads has no changes, failsWhen or dryRun")
		}
	case EffectCheck:
		if s.FailsWhen == "" || s.Changes != "" || s.DryRun {
			return errors.New("a check says when it fails (failsWhen), and has no changes or dryRun")
		}
	case EffectChange:
		if s.Changes == "" || s.FailsWhen != "" {
			return errors.New("a script that changes the computer says what it changes (changes), and has no failsWhen")
		}
	default:
		return fmt.Errorf("the effect %q is not read, check or change", s.Effect)
	}
	for _, text := range []string{s.Changes, s.FailsWhen} {
		if text != "" && (strings.HasSuffix(text, ".") || text != strings.TrimSpace(text)) {
			return fmt.Errorf("%q completes a sentence: no full stop and no spaces around it", text)
		}
	}
	for _, text := range []string{s.Requires, s.Notes} {
		if text != "" && !sentence(text) {
			return fmt.Errorf("%q must be one or more sentences, each ending in a full stop", text)
		}
	}
	seen := map[string]bool{}
	for _, a := range s.Arguments {
		switch {
		case !argPattern.MatchString(a.Name):
			return fmt.Errorf("the argument name %q is not letters and digits starting with a letter", a.Name)
		case seen[strings.ToLower(a.Name)]:
			return fmt.Errorf("the argument %q is described twice", a.Name)
		case !sentence(a.Description):
			return fmt.Errorf("the description of the argument %q must be a sentence ending in a full stop", a.Name)
		case a.Switch && (a.Value != "" || a.Default != "" || a.Required):
			return fmt.Errorf("the switch %q takes no value, default or required", a.Name)
		case !a.Switch && a.Value == "":
			return fmt.Errorf("the argument %q does not say what to type (value)", a.Name)
		case a.Required && a.Default != "":
			return fmt.Errorf("the argument %q is required and has a default", a.Name)
		}
		seen[strings.ToLower(a.Name)] = true
	}
	if s.DryRun != seen[map[string]string{Windows: "whatif", Linux: "dryrun"}[s.Platform]] {
		return errors.New("dryRun and the WhatIf (Windows) or DryRun (Linux) argument go together")
	}
	return checkBody(s)
}

// sentence reports whether text reads as sentences: it starts with a
// capital or a digit, ends in a full stop and has no line breaks.
func sentence(text string) bool {
	if text == "" || text != strings.TrimSpace(text) || strings.ContainsAny(text, "\r\n\t") || !strings.HasSuffix(text, ".") {
		return false
	}
	first, _ := utf8.DecodeRuneInString(text)
	return first >= 'A' && first <= 'Z' || first >= '0' && first <= '9'
}

// describe composes what the console shows for the script.
func (s *Script) describe() string {
	var b strings.Builder
	b.WriteString(s.Summary)
	switch s.Effect {
	case EffectRead:
		b.WriteString("\n\nRead-only: it changes nothing on the computer.")
	case EffectCheck:
		b.WriteString("\n\nCheck: read-only. The run fails (exit code 1) when " + s.FailsWhen + ".")
	case EffectChange:
		b.WriteString("\n\nChanges the computer: " + s.Changes + ".")
		if s.DryRun {
			b.WriteString(" With " + map[string]string{Windows: "-WhatIf", Linux: "--dry-run"}[s.Platform] + " it only says what it would do.")
		}
	}
	if s.Requires != "" {
		b.WriteString("\n\nNeeds: " + s.Requires)
	}
	if len(s.Arguments) > 0 {
		b.WriteString("\n\nArguments, each on its own line (name, then value on the next line):")
		for _, a := range s.Arguments {
			b.WriteString("\n" + s.flag(a))
			switch {
			case a.Switch:
			case a.Required:
				b.WriteString(" <" + a.Value + "> (required)")
			default:
				b.WriteString(" <" + a.Value + ">")
			}
			b.WriteString(": " + a.Description)
			if a.Default != "" {
				b.WriteString(" Default: " + a.Default + ".")
			}
		}
	} else {
		b.WriteString("\n\nIt takes no arguments.")
	}
	if s.Notes != "" {
		b.WriteString("\n\n" + s.Notes)
	}
	return b.String()
}

// flag is an argument as it is typed: -Days on Windows, --days on Linux.
func (s *Script) flag(a Argument) string {
	if s.Platform == Windows {
		return "-" + a.Name
	}
	return "--" + kebab(a.Name)
}

// kebab turns DryRun into dry-run.
func kebab(name string) string {
	var b strings.Builder
	for i, r := range name {
		if r >= 'A' && r <= 'Z' {
			if i > 0 {
				b.WriteByte('-')
			}
			r += 'a' - 'A'
		}
		b.WriteRune(r)
	}
	return b.String()
}
