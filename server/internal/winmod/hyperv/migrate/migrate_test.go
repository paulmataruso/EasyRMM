package migrate

import (
	"encoding/json"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

func readFile(t *testing.T, name string) string {
	t.Helper()
	b, err := os.ReadFile(name) //nolint:gosec // the package's own sources
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

// script is a generated script of the package.
func script(t *testing.T, name string) string {
	t.Helper()
	return readFile(t, filepath.Join("scripts", name+".ps1"))
}

func byName(t *testing.T) map[string]winmod.Action {
	t.Helper()
	m := map[string]winmod.Action{}
	for _, a := range Actions() {
		m[a.Name] = a
	}
	return m
}

// The catalog is ADR-0115 section 3's rows: the check, a read the server gates; the two halves, tier 3 operations of hyperv.manage that
// make a pair binding the VM and the folder.
func TestTheCatalogIsTheADRs(t *testing.T) {
	all := byName(t)
	if len(all) != 3 || len(pins) != 3 {
		t.Fatalf("%d actions, %d pins", len(all), len(pins))
	}
	c := all[CheckAction]
	if c.Permission != rbac.PermHyperVManage || c.Changes || c.NeedsConfirm() || c.Operation != "" || !c.Gated || c.Guard == nil {
		t.Errorf("check: %s changes %v confirm %v operation %q gated %v", c.Permission, c.Changes, c.NeedsConfirm(), c.Operation, c.Gated)
	}
	r, s := all[ReceiveAction], all[SendAction]
	for _, a := range []winmod.Action{r, s} {
		if a.Permission != rbac.PermHyperVManage || !a.Changes || !a.Destructive || a.Subject != "vmName" || !a.NeedsStepUp() {
			t.Errorf("%s: %s changes %v destructive %v subject %q", a.Name, a.Permission, a.Changes, a.Destructive, a.Subject)
		}
		if a.Pair == nil || !slices.Equal(a.Pair.Bind, []string{"vmId", "vmName", "path"}) {
			t.Errorf("%s: pair %+v", a.Name, a.Pair)
		}
		for _, drop := range []string{"hyperv.vm_list", "hyperv.vm_get"} {
			if !slices.Contains(a.Invalidates, drop) {
				t.Errorf("%s does not drop %s", a.Name, drop)
			}
		}
		for _, p := range a.Params {
			// What the hosts are told by the server alone is never a parameter a caller sends.
			if strings.HasPrefix(p.Name, "_") || p.Name == "destinationServer" {
				t.Errorf("%s declares %q", a.Name, p.Name)
			}
		}
	}
	if r.Operation != KindReceive || r.Pair.Role != winmod.PairReceive || r.Pair.Partner != KindSend || r.Reserve == nil {
		t.Errorf("receive: %q %+v reserve %v", r.Operation, r.Pair, r.Reserve != nil)
	}
	if s.Operation != KindSend || s.Pair.Role != winmod.PairSend || s.Pair.Partner != KindReceive || !s.EndsVM || s.Guard == nil {
		t.Errorf("send: %q %+v ends %v", s.Operation, s.Pair, s.EndsVM)
	}
	for name, a := range all {
		if agentproto.HashScript(a.Script) != a.ScriptSHA256 {
			t.Errorf("%s: run gen.sh and review pins.go", name)
		}
	}
}

// The receive reserves the size the check gave, on the parent folder's volume.
func TestReceiveReserves(t *testing.T) {
	got := reserveOf(map[string]any{"path": `D:\VMs`, "sizeMb": int64(2048)})
	if len(got) != 1 || got[0].VolumeID != "d" || got[0].Bytes != 2048<<20 {
		t.Fatalf("%+v", got)
	}
	if got := reserveOf(map[string]any{"path": `D:\VMs`}); got != nil {
		t.Fatalf("no size reserved %+v", got)
	}
}

func TestNetworks(t *testing.T) {
	const a, b = "c9b1f65b-6a47-4d67-9bd6-68e2b206be22", "c065e337-0421-4cb1-bccb-509419d2a771"
	for in, ok := range map[string]bool{
		"":                               true,
		a + "=" + b:                      true,
		a + "=" + b + ", " + b + "=" + a: true,
		a + "=" + b + "," + strings.ToUpper(a) + "=" + b: false, // the same adapter twice
		a:                     false,
		a + "=" + b + "=" + b: false,
		a + "=switch name":    false,
	} {
		if (checkNetworks(in) == "") != ok {
			t.Errorf("%q: %q", in, checkNetworks(in))
		}
	}
}

// The steps file cannot see the scripts' library, and the scripts cannot see the steps file: the CIM helpers are in both.
func TestSharedBlockIsIdentical(t *testing.T) {
	block := func(text string) string {
		const from, to = "# ==== migrate (W3-3a)", "# ==== end of the shared block ===="
		i, j := strings.Index(text, from), strings.Index(text, to)
		if i < 0 || j < i {
			t.Fatal("a file has no shared block")
		}
		return text[i : j+len(to)]
	}
	if block(readFile(t, "src/lib.txt")) != block(readFile(t, "src/steps.psm1")) {
		t.Fatal("the shared block of src/lib.txt and src/steps.psm1 differ")
	}
}

// The journals are the contract's (section 6.6): the receive prepares the folder, waits, and keeps the folder; the send is one atomic job
// that ends the operation on a failure. Nothing changes a host before its journal entry exists.
func TestSteps(t *testing.T) {
	recv := readFile(t, "src/vm_migrate_receive.body")
	for _, want := range []string{
		`[pscustomobject]@{ name = 'folder'; title = 'Prepare the folder and the switches'; atomic = $true; onFail = 'end'; rollback = 'remove_folder' }`,
		`[pscustomobject]@{ name = 'await'; title = 'Wait for the virtual machine'; await = $true; onFail = 'end' }`,
		`[pscustomobject]@{ name = 'keep'; title = 'Keep the folder for the virtual machine'; atomic = $true }`,
		"Start-HvOperation 'migrate_receive' 'vm_migrate_receive'",
		"Assert-SpaceReserve $folder $bytes (Get-Prop $p '_reserved')",
	} {
		if !strings.Contains(recv, want) {
			t.Errorf("the receive has no %q", want)
		}
	}
	send := readFile(t, "src/vm_migrate.body")
	for _, want := range []string{
		`[pscustomobject]@{ name = 'move'; title = 'Move the virtual machine to the other host'; atomic = $true; onFail = 'end' }`,
		`[pscustomobject]@{ name = 'note_folder'; title = 'List the folder it left in Leftovers'; atomic = $true }`,
		"Start-HvOperation 'migrate_send' 'vm_migrate'",
		"Get-Text $p '_destination'",
		"Get-Prop $p '_receive'",
		"Stop-With 'insufficient_space'",
	} {
		if !strings.Contains(send, want) {
			t.Errorf("the send has no %q", want)
		}
	}
	for name, body := range map[string]string{"receive": recv, "send": send} {
		if strings.Contains(body, "CreateDirectory") || strings.Contains(body, "MigrateVirtualSystemToHost") {
			t.Errorf("the %s changes the host before its journal entry exists", name)
		}
	}
	steps := readFile(t, "src/steps.psm1")
	for _, fn := range []string{"Invoke-Step-migrate_receive-folder", "Test-Step-migrate_receive-folder", "Undo-remove_folder",
		"Test-Step-migrate_receive-await", "Get-Progress-migrate_receive-await", "Invoke-Step-migrate_receive-keep", "Test-Step-migrate_receive-keep",
		"Get-Safe-migrate_receive", "Invoke-Step-migrate_send-move", "Test-Step-migrate_send-move", "Find-Step-migrate_send-move", "Invoke-Step-migrate_send-note_folder",
		"Test-Step-migrate_send-note_folder", "Get-Safe-migrate_send"} {
		if !strings.Contains(steps, "function "+fn+"(") {
			t.Errorf("the steps file has no %s", fn)
		}
	}
	// The move is started once: a Resume that finds neither the moved VM nor its job refuses, and never calls Hyper-V again.
	move := steps[strings.Index(steps, "function Invoke-Step-migrate_send-move("):strings.Index(steps, "function Test-Step-migrate_send-move(")]
	stop, call := strings.Index(move, "Stop-With 'move_not_resumable'"), strings.Index(move, "MigrateVirtualSystemToHost")
	if stop < 0 || call < stop {
		t.Error("the move step does not refuse a second start before it calls Hyper-V")
	}
	// The folder is written down before it is made, and the state the VM starts in before the move starts.
	folder := steps[strings.Index(steps, "function Invoke-Step-migrate_receive-folder("):strings.Index(steps, "function Test-Step-migrate_receive-folder(")]
	if strings.Index(folder, "Save-OpEntry") > strings.Index(folder, "CreateDirectory") {
		t.Error("the folder is made before the journal records it")
	}
	if strings.Index(move, "startState") > strings.Index(move, "MigrateVirtualSystemToHost") {
		t.Error("the start state is recorded after the move started")
	}
	// The folder the VM leaves is a leftover only after the move: a canceled move leaves the VM in it.
	if strings.Contains(move, "Add-OpOutput") {
		t.Error("the move step records the source folder before the move")
	}
	// The transport is the host's own option (S1): 5 is TCP, 32768 SMB.
	lib := readFile(t, "src/lib.txt")
	for _, want := range []string{"option = 'smb'; transport = 32768", "option = 'tcpip'; transport = 5", "option = 'compression'; transport = 5; compression = $true"} {
		if !strings.Contains(lib, want) {
			t.Errorf("the transport has no %q", want)
		}
	}
}

// Hyper-V's own answers are decided by numbers, never by their text: the check maps return values, the job's state and error code, and
// the message IDs, and passes the messages on only to be shown.
func TestVerdictByNumbers(t *testing.T) {
	lib := readFile(t, "src/lib.txt")
	v := lib[strings.Index(lib, "function Get-MgVerdict("):]
	v = v[:strings.Index(v, "\n}\n")]
	for _, want := range []string{"32770", "32769", "20312", "20306", "20304", "migration_disabled", "peer_not_trusted", "migration_auth", "migration_unreachable", "migration_incompatible"} {
		if !strings.Contains(v, want) {
			t.Errorf("the verdict has no %q", want)
		}
	}
	if strings.Contains(v, ".message") || strings.Contains(v, "-match") || strings.Contains(v, "-like") {
		t.Error("the verdict reads a message's text")
	}
}

// Every refusal the steps file prints reads well in Tasks: a code of the console's tables, or a step's own code whose message is the
// sentence Tasks shows (a full sentence that says what to do).
func TestEveryStepRefusalHasAText(t *testing.T) {
	all := ""
	for _, area := range []string{"migrate", "core", "hostops", "transfer", "storage", "trust", "network"} {
		all += readFile(t, "../../../../../web/src/pages/devices/modules/hyperv/"+area+"/refusals.ts")
	}
	stops := regexp.MustCompile(`Stop-With\s+'([a-z][a-z0-9_]*)'\s+'([^']*)'`).FindAllStringSubmatch(readFile(t, "src/steps.psm1"), -1)
	if len(stops) == 0 {
		t.Fatal("no refusals in the steps file")
	}
	for _, m := range stops {
		if regexp.MustCompile(`(?m)^\s*` + m[1] + `:\s*\n?\s*"`).MatchString(all) {
			continue
		}
		if len(m[2]) < 40 || !strings.HasSuffix(m[2], ".") {
			t.Errorf("the step refusal %q has no text in the console's tables and its message is not a sentence: %q", m[1], m[2])
		}
	}
}

// The lab's answers (scrubbed) decode into the types the console reads.
func TestLabResultsDecode(t *testing.T) {
	files, err := filepath.Glob("testdata/*.json")
	if err != nil || len(files) == 0 {
		t.Fatalf("no fixtures: %v", err)
	}
	scripts := map[string]string{CheckAction: "vm_migrate_check", ReceiveAction: "vm_migrate_receive", SendAction: "vm_migrate"}
	for _, f := range files {
		var env struct {
			Action string          `json:"action"`
			Data   json.RawMessage `json:"data"`
			Error  *struct {
				Code string `json:"code"`
			} `json:"error"`
		}
		if err := json.Unmarshal([]byte(readFile(t, f)), &env); err != nil {
			t.Fatalf("%s: %v", f, err)
		}
		// A refusal the lab saw is one the script prints.
		if env.Error != nil {
			if !strings.Contains(script(t, scripts[env.Action]), "'"+env.Error.Code+"'") {
				t.Errorf("%s: %s is not a refusal of %s", f, env.Error.Code, env.Action)
			}
			continue
		}
		switch env.Action {
		case CheckAction:
			var c Checked
			if err := json.Unmarshal(env.Data, &c); err != nil || c.VMID == "" || c.Destination == "" {
				t.Errorf("%s: %v %+v", f, err, c)
			}
			if c.Ready != (len(c.Problems) == 0) {
				t.Errorf("%s: ready %v with %d problems", f, c.Ready, len(c.Problems))
			}
			for _, p := range c.Problems {
				if !strings.Contains(script(t, "vm_migrate_check"), "'"+p.Code+"'") {
					t.Errorf("%s: the check does not give %s", f, p.Code)
				}
			}
		case ReceiveAction, SendAction:
			var s Started
			if err := json.Unmarshal(env.Data, &s); err != nil || s.OpID == "" || s.State == "" {
				t.Errorf("%s: %v %+v", f, err, s)
			}
		case "hyperv.op_status":
			// The halves' journals have the steps the scripts plan, and a move that ended left only its folders.
			var halves map[string]struct {
				Kind  string `json:"kind"`
				State string `json:"state"`
				Steps []struct {
					Name string `json:"name"`
				} `json:"steps"`
			}
			if err := json.Unmarshal(env.Data, &halves); err != nil || len(halves) == 0 {
				t.Fatalf("%s: %v", f, err)
			}
			want := map[string]string{KindSend: "move,note_folder", KindReceive: "folder,await,keep"}
			for _, h := range halves {
				var names []string
				for _, s := range h.Steps {
					names = append(names, s.Name)
				}
				if strings.Join(names, ",") != want[h.Kind] || h.State != "succeeded" {
					t.Errorf("%s: %s %s steps %v", f, h.Kind, h.State, names)
				}
			}
		case "hyperv.job_cancel":
			var c struct {
				Outcome string `json:"outcome"`
			}
			if err := json.Unmarshal(env.Data, &c); err != nil || (c.Outcome != "canceled" && c.Outcome != "finished_first") {
				t.Errorf("%s: %v %+v", f, err, c)
			}
		default:
			t.Errorf("%s: unknown action %s", f, env.Action)
		}
	}
}
