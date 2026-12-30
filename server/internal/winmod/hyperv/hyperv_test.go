package hyperv

import (
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

func isAccessRefusal(code string) bool {
	_, ok := hvaccess.Refusals[code]
	return ok
}

// sources are every PowerShell source of the module: the shared and per-package libraries and every body.
func sources(t *testing.T) map[string]string {
	t.Helper()
	var files []string
	// network/src/external.txt is a fragment only the "# @change" scripts and their runner carry (WP-X); it is held to the same checks.
	for _, pat := range []string{"*/src/*.body", "*/src/lib.txt", "network/src/external.txt"} {
		m, err := filepath.Glob(pat)
		if err != nil {
			t.Fatal(err)
		}
		files = append(files, m...)
	}
	if len(files) < 8 {
		t.Fatalf("found %d PowerShell sources", len(files))
	}
	out := map[string]string{}
	for _, f := range files {
		b, err := os.ReadFile(f) //nolint:gosec // the repository's own sources
		if err != nil {
			t.Fatal(err)
		}
		out[f] = string(b)
	}
	return out
}

func TestCatalogueBuilds(t *testing.T) {
	c, err := winmod.NewCatalog(Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	for _, a := range c.Actions() {
		if !strings.HasPrefix(a.Name, "hyperv.") {
			t.Errorf("%s is not a hyperv action", a.Name)
		}
	}
	if AlertKinds().Module != "hyperv" {
		t.Error("the alert registration names another module")
	}
}

// A job's script is at most 512 KiB (the jobs table's check): a longer one fails only when it is run, so it is caught here.
func TestEveryScriptFitsAJob(t *testing.T) {
	for _, a := range Actions() {
		if len(a.Script) > 512<<10 {
			t.Errorf("%s: its script is %d bytes, over the %d a job takes", a.Name, len(a.Script), 512<<10)
		}
	}
}

// The runner's and the steps' texts are gzipped in a script; what comes out is the text its SHA-256 pins.
func TestEmbeddedTextsMatchTheirPins(t *testing.T) {
	blob := regexp.MustCompile(`(?m)^\$(HvRunText|HvStepsText) = Expand-HvText '([A-Za-z0-9+/=]+)'$`)
	sha := regexp.MustCompile(`(?m)^\$(HvRunSha|HvStepsSha) = '([0-9a-f]*)'$`)
	checked := 0
	for _, a := range Actions() {
		if !strings.Contains(a.Script, "$HvRunText = ") {
			continue
		}
		pins := map[string]string{}
		for _, m := range sha.FindAllStringSubmatch(a.Script, -1) {
			pins[m[1]] = m[2]
		}
		blobs := blob.FindAllStringSubmatch(a.Script, -1)
		if len(blobs) != 2 {
			t.Errorf("%s: %d embedded texts, want 2", a.Name, len(blobs))
			continue
		}
		for _, m := range blobs {
			packed, err := base64.StdEncoding.DecodeString(m[2])
			if err != nil {
				t.Fatalf("%s: %s: %v", a.Name, m[1], err)
			}
			r, err := gzip.NewReader(bytes.NewReader(packed))
			if err != nil {
				t.Fatalf("%s: %s: %v", a.Name, m[1], err)
			}
			text, err := io.ReadAll(r)
			if err != nil {
				t.Fatalf("%s: %s: %v", a.Name, m[1], err)
			}
			name := strings.TrimSuffix(m[1], "Text") + "Sha"
			want := ""
			if len(text) > 0 { // a package with no steps file pins nothing
				sum := sha256.Sum256(text)
				want = hex.EncodeToString(sum[:])
			}
			if got, ok := pins[name]; !ok || got != want {
				t.Errorf("%s: $%s is %q, the text's is %q", a.Name, name, got, want)
			}
		}
		checked++
	}
	if checked == 0 {
		t.Fatal("no script carries the runner")
	}
}

// The generated scripts and pins are what src/ builds.
func TestGenCheck(t *testing.T) {
	if _, err := exec.LookPath("bash"); err != nil {
		t.Skip("no bash")
	}
	if _, err := exec.LookPath("python3"); err != nil {
		t.Skip("no python3")
	}
	out, err := exec.Command("bash", "./gen.sh", "--check").CombinedOutput() //nolint:gosec // G204: this folder's own script
	if err != nil {
		t.Fatalf("gen.sh --check: %v\n%s", err, out)
	}
}

var (
	cmdlet = regexp.MustCompile(`\b(Get|New|Set|Remove|Start|Stop|Add|Enable|Disable|Rename|Checkpoint|Restore|Move|Export|Import|Update|Connect|Disconnect|Measure|Resume|Suspend|Reset|Save|Compare|Optimize|Mount|Dismount|Test|Convert|Merge)-(VM|VHD)[A-Za-z]*`)
	// A Hyper-V cmdlet that takes an object by a name the caller could make a wildcard.
	nameParam = regexp.MustCompile(`(?i)\s-(Name|VMName|SwitchName|SnapshotName|VMSnapshotName)\b`)
	// The cmdlets that create a thing may be given its new name.
	creating = regexp.MustCompile(`Hyper-V\\(New-VM|New-VMSwitch|Rename-VM\w*|Checkpoint-VM|Set-VMNetworkAdapter|Add-VMNetworkAdapter)\b`)
	message  = regexp.MustCompile(`(?i)\.Message\s+-(c?)(match|like|eq|ne|notmatch|notlike|contains)\b|-(c?)(match|like)\b[^\n]*\.Message`)
)

// Every Hyper-V cmdlet is module-qualified and finds its object by ID (ADR-0099 section 5.1, B1): no -Name, -VMName,
// -SwitchName or -SnapshotName from a parameter, no -like, and a name is only compared with -eq or -ceq.
func TestNoNameLookups(t *testing.T) {
	for f, s := range sources(t) {
		for i, line := range strings.Split(s, "\n") {
			code, _, _ := strings.Cut(line, " #")
			if strings.HasPrefix(strings.TrimSpace(code), "#") {
				continue
			}
			where := f + ":" + strconv.Itoa(i+1)
			if strings.Contains(code, "Hyper-V\\") && nameParam.MatchString(code) && !creating.MatchString(code) {
				t.Errorf("%s: a Hyper-V cmdlet takes an object by name: %s", where, strings.TrimSpace(line))
			}
			for _, m := range cmdlet.FindAllStringIndex(code, -1) {
				if m[0] < len("Hyper-V\\") || code[m[0]-len("Hyper-V\\"):m[0]] != "Hyper-V\\" {
					t.Errorf("%s: %q is not module-qualified (Hyper-V\\...)", where, code[m[0]:m[1]])
				}
			}
			if regexp.MustCompile(`(?i)\s-like\b|\s-notlike\b`).MatchString(code) {
				t.Errorf("%s: -like reads a name as a pattern; use .StartsWith(..., OrdinalIgnoreCase): %s", where, strings.TrimSpace(line))
			}
		}
	}
}

func TestTheNameLookupCheckCatchesTheBug(t *testing.T) {
	bad := `Hyper-V\Get-VM -Name $x`
	if !nameParam.MatchString(bad) || creating.MatchString(bad) {
		t.Fatal("the check does not see a lookup by name")
	}
	if !creating.MatchString(`Hyper-V\New-VM -Name $x`) {
		t.Fatal("a creating cmdlet may take a new name")
	}
}

// A message is display text: a script never decides by what it says (a language pack translates it).
func TestNoMessageMatching(t *testing.T) {
	for f, s := range sources(t) {
		if message.MatchString(s) {
			t.Errorf("%s decides by a message's text", f)
		}
	}
	for _, bad := range []string{`$_.Exception.Message -match 'x'`, `$e.Message -like '*x*'`, `$x.Message -eq 'a'`, `if ($err.Exception.Message -ceq 'a')`} {
		if !message.MatchString(bad) {
			t.Errorf("the check misses %q", bad)
		}
	}
}

var (
	stopCode    = regexp.MustCompile(`Stop-With\s+'([a-z][a-z0-9_]*)'`)
	refusalKey  = regexp.MustCompile(`(?m)^\s*([a-z][a-z0-9_]*):\s*"`)
	webRefusals = "../../../../web/src/pages/devices/modules/hyperv"
)

// Every refusal code a script can print has a sentence in the console's refusal table, and the table holds no code that
// no script prints (ADR-0099 section 9).
func TestEveryRefusalHasAText(t *testing.T) {
	used := map[string]string{}
	for f, s := range sources(t) {
		for _, m := range stopCode.FindAllStringSubmatch(s, -1) {
			used[m[1]] = f
		}
	}
	files, err := filepath.Glob(webRefusals + "/*/refusals.ts")
	if err != nil || len(files) == 0 {
		t.Fatalf("no refusal tables under %s: %v", webRefusals, err)
	}
	have := map[string]bool{}
	for _, f := range files {
		b, err := os.ReadFile(f) //nolint:gosec // the repository's own sources
		if err != nil {
			t.Fatal(err)
		}
		for _, m := range refusalKey.FindAllStringSubmatch(string(b), -1) {
			have[m[1]] = true
		}
	}
	for code, f := range used {
		if !have[code] {
			t.Errorf("%s prints the refusal %q, which has no text in %s", f, code, webRefusals)
		}
	}
	for code := range have {
		// The access feature's codes (ADR-0104) come from the contract, not from a script: the relay, the install and the
		// server print them. They are held to the contract's own table below.
		if _, ok := used[code]; !ok && !isAccessRefusal(code) {
			t.Errorf("the table has a text for %q, which no script prints", code)
		}
	}
}

// The access feature's refusal codes (ADR-0104) are in the console's joined table with the contract's sentence, each in
// one file only, and the codes the contract reuses are in the table already.
func TestAccessRefusalsAreInTheTable(t *testing.T) {
	files, err := filepath.Glob(webRefusals + "/*/refusals.ts")
	if err != nil || len(files) == 0 {
		t.Fatalf("no refusal tables: %v", err)
	}
	where := map[string][]string{}
	text := map[string]string{}
	line := regexp.MustCompile(`(?m)^\s*([a-z][a-z0-9_]*):\s*("(?:[^"\\]|\\.)*")`)
	for _, f := range files {
		b, err := os.ReadFile(f) //nolint:gosec // the repository's own sources
		if err != nil {
			t.Fatal(err)
		}
		for _, m := range line.FindAllStringSubmatch(string(b), -1) {
			where[m[1]] = append(where[m[1]], f)
			if s, err := strconv.Unquote(m[2]); err == nil {
				text[m[1]] = s
			}
		}
	}
	for code, sentence := range hvaccess.Refusals {
		if len(where[code]) != 1 || !strings.HasSuffix(where[code][0], "access/refusals.ts") {
			t.Errorf("%s must be in access/refusals.ts only: %v", code, where[code])
		}
		if text[code] != sentence {
			t.Errorf("%s: the console says %q, the contract %q", code, text[code], sentence)
		}
	}
	for _, code := range hvaccess.ReusedRefusals {
		if len(where[code]) != 1 {
			t.Errorf("the reused code %s is in %d tables", code, len(where[code]))
		}
	}
}

func TestEveryScriptImportsFirstExceptTheTwoThatDoNot(t *testing.T) {
	// status and tools_install answer without the module. The four that only read or change the journal and the runner's task must work
	// with the service stopped, which is when an interrupted operation matters most.
	exempt := map[string]bool{"status": true, "tools_install": true, "op_status": true, "op_close": true, "hold_release": true, "runner_repair": true}
	bodies, _ := filepath.Glob("*/src/*.body")
	for _, f := range bodies {
		name := strings.TrimSuffix(filepath.Base(f), ".body")
		b, err := os.ReadFile(f) //nolint:gosec // the repository's own sources
		if err != nil {
			t.Fatal(err)
		}
		has := strings.Contains(string(b), "    Import-HyperV\n")
		if exempt[name] == has {
			t.Errorf("%s: Import-HyperV present = %v, want %v", name, has, !exempt[name])
		}
	}
}
