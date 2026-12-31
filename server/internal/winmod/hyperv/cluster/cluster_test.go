package cluster

import (
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

func byName(t *testing.T) map[string]winmod.Action {
	t.Helper()
	m := map[string]winmod.Action{}
	for _, a := range Actions() {
		m[a.Name] = a
	}
	return m
}

// The catalog is ADR-0115 sections 7 and 9: the read; the two halves, tier 3 operations of hyperv.manage that make a
// pair binding the role, the machine and the kind of move; the storage move, tier 2; the role's start, tier 1,
// hyperv.operate, gated by the server; and its two stops, confirmed as the same stop of a machine that is not clustered.
func TestTheCatalogIsTheADRs(t *testing.T) {
	all := byName(t)
	if len(all) != 7 || len(pins) != 7 {
		t.Fatalf("%d actions, %d pins", len(all), len(pins))
	}
	s := all[StatusAction]
	if s.Permission != rbac.PermHyperVView || s.Changes || s.NeedsConfirm() || s.Freshness != time.Minute || s.Operation != "" {
		t.Errorf("cluster_status: %s changes %v confirm %v fresh %v", s.Permission, s.Changes, s.NeedsConfirm(), s.Freshness)
	}
	r, m := all[ReceiveAction], all[MoveAction]
	for _, a := range []winmod.Action{r, m} {
		if a.Permission != rbac.PermHyperVManage || !a.Destructive || a.Subject != "vmName" || !a.NeedsStepUp() || a.Guard != nil {
			t.Errorf("%s: %s destructive %v subject %q guarded %v", a.Name, a.Permission, a.Destructive, a.Subject, a.Guard != nil)
		}
		if a.Pair == nil || !slices.Equal(a.Pair.Bind, []string{"groupId", "vmId", "vmName", "type"}) {
			t.Errorf("%s: pair %+v", a.Name, a.Pair)
		}
	}
	if r.Operation != KindReceive || r.Pair.Role != winmod.PairReceive || r.Pair.Partner != KindMove {
		t.Errorf("receive: %q %+v", r.Operation, r.Pair)
	}
	if m.Operation != KindMove || m.Pair.Role != winmod.PairSend || m.Pair.Partner != KindReceive || !m.EndsVM {
		t.Errorf("move: %q %+v ends %v", m.Operation, m.Pair, m.EndsVM)
	}
	st := all[MoveStorageAction]
	if st.Permission != rbac.PermHyperVManage || st.Destructive || !st.Confirm || st.Operation != "storage_move" || st.Reserve == nil || st.Guard != nil {
		t.Errorf("storage: %s destructive %v confirm %v operation %q", st.Permission, st.Destructive, st.Confirm, st.Operation)
	}
	b := all[StartAction]
	if b.Permission != rbac.PermHyperVOperate || !b.Changes || b.NeedsConfirm() || !b.Gated || b.Operation != "" {
		t.Errorf("start: %s changes %v confirm %v gated %v", b.Permission, b.Changes, b.NeedsConfirm(), b.Gated)
	}
	stop, off := all[StopAction], all[TurnOffAction]
	if stop.Permission != rbac.PermHyperVOperate || !stop.Confirm || stop.Destructive || stop.NeedsStepUp() || !stop.Gated || !stop.EndsVM || stop.Subject != "vmName" {
		t.Errorf("stop: %+v", stop)
	}
	if off.Permission != rbac.PermHyperVOperate || !off.Destructive || !off.NeedsStepUp() || !off.Gated || !off.EndsVM || off.Subject != "vmName" {
		t.Errorf("turn off: %+v", off)
	}
	for _, bad := range []string{`"turn_off"`, `"reset"`, `null`} {
		params := `{"groupId":"a1a1a1a1-0000-4000-8000-000000000001","vmId":"a1a1a1a1-0000-4000-8000-000000000002","vmName":"a","how":` + bad + `}`
		if _, err := stop.Validate([]byte(params)); err == nil {
			t.Errorf("stop took how=%s", bad)
		}
	}
	for name, a := range all {
		if agentproto.HashScript(a.Script) != a.ScriptSHA256 {
			t.Errorf("%s: run gen.sh and review pins.go", name)
		}
		for _, p := range a.Params {
			// What a host is told by the server alone is never a parameter a caller sends.
			if strings.HasPrefix(p.Name, "_") || p.Name == "node" {
				t.Errorf("%s declares %q", name, p.Name)
			}
		}
	}
}

// The read changes nothing: no cmdlet that changes a cluster is called by it.
func TestTheStatusReadChangesNothing(t *testing.T) {
	a := byName(t)[StatusAction]
	body := a.Script[strings.Index(a.Script, "Get-Service -Name ClusSvc -ErrorAction SilentlyContinue\n    # A computer"):]
	for _, verb := range []string{"Move-Cluster", "Start-Cluster", "Stop-Cluster", "Set-Cluster", "Remove-Cluster", "Add-Cluster", "Suspend-Cluster", "Resume-Cluster", "Invoke-CauRun"} {
		if strings.Contains(body, verb) {
			t.Errorf("cluster_status uses %s", verb)
		}
	}
}

// The block the scripts and the runner's steps file share is the same text in both.
func TestTheSharedBlockIsTheSame(t *testing.T) {
	block := func(name, start, end string) string {
		b, err := os.ReadFile(name)
		if err != nil {
			t.Fatal(err)
		}
		s := string(b)
		from := strings.Index(s, start)
		to := strings.Index(s, end)
		if from < 0 || to < from {
			t.Fatalf("%s: no block %q", name, start)
		}
		return s[from:to]
	}
	const shared, sharedEnd = "# ==== cluster (W3-8b)", "# ==== end of the shared block ===="
	if block("src/lib.txt", shared, sharedEnd) != block("src/steps.psm1", shared, sharedEnd) {
		t.Error("src/lib.txt and src/steps.psm1 differ in their shared block")
	}
	const reason, reasonEnd = "# ==== failure reason:", "# ==== end of the failure reason ===="
	if block("src/cluster_role_start.body", reason, reasonEnd) != block("src/steps.psm1", reason, reasonEnd) {
		t.Error("src/cluster_role_start.body and src/steps.psm1 differ in the failure reason")
	}
}

// Only a folder below a cluster shared volume reserves space, by its volume.
func TestAStorageMoveReservesOnItsVolume(t *testing.T) {
	for path, want := range map[string]string{
		`C:\ClusterStorage\Volume1\web`: `c:\clusterstorage\volume1`,
		`c:\clusterstorage\V2\a\b\`:     `c:\clusterstorage\v2`,
		`C:\ClusterStorage\Volume1`:     "",
		`C:\VMs\web`:                    "",
		``:                              "",
	} {
		if got := CSVVolume(path); got != want {
			t.Errorf("%q: %q, want %q", path, got, want)
		}
	}
	if got := reserveOf(map[string]any{"path": `C:\ClusterStorage\Volume1\web`, "sizeMb": int64(2)}); len(got) != 1 || got[0].Bytes != 2<<20 {
		t.Errorf("reserve %+v", got)
	}
}

func TestResultIsStrictAndKeepsUnknowns(t *testing.T) {
	a := byName(t)[StatusAction]
	data := `{"state":"ok","localNode":"N1","name":"C1","id":"","nodes":[{"name":"N1","state":"up"}],"volumes":[{"id":"v","name":"Cluster Disk 1","path":"C:\\ClusterStorage\\Volume1","sizeBytes":null,"freeBytes":null,"ownerNode":"N1","state":"online","redirected":null}],"roles":[{"groupId":"g","vmId":"","name":"web","ownerNode":"N1","state":"online"}],"cauRunning":null,"truncated":false}`
	res, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + data + `,"error":null}`)
	if err != nil || !res.OK {
		t.Fatalf("%v", err)
	}
	if !strings.Contains(string(res.Data), `"cauRunning":null`) || !strings.Contains(string(res.Data), `"redirected":null`) {
		t.Errorf("an unknown became a value: %s", res.Data)
	}
}
