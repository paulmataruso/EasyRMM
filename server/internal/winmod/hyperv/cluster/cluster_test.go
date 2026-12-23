package cluster

import (
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

func TestTheOneActionIsARead(t *testing.T) {
	all := Actions()
	if len(all) != 1 || len(pins) != 1 {
		t.Fatalf("%d actions, %d pins, want one of each", len(all), len(pins))
	}
	a := all[0]
	if a.Name != "hyperv.cluster_status" || a.Permission != rbac.PermHyperVView || a.Changes || a.NeedsConfirm() || a.Freshness != time.Minute || a.Operation != "" {
		t.Errorf("cluster_status: %s %s changes %v confirm %v fresh %v operation %q", a.Name, a.Permission, a.Changes, a.NeedsConfirm(), a.Freshness, a.Operation)
	}
	if agentproto.HashScript(a.Script) != a.ScriptSHA256 {
		t.Error("run gen.sh and review pins.go")
	}
	// A read: no cmdlet that changes a cluster is in the script.
	body := a.Script[strings.Index(a.Script, "Get-Service -Name ClusSvc"):]
	for _, verb := range []string{"Move-Cluster", "Start-Cluster", "Stop-Cluster", "Set-Cluster", "Remove-Cluster", "Add-Cluster", "Suspend-Cluster", "Resume-Cluster", "Invoke-CauRun"} {
		if strings.Contains(body, verb) {
			t.Errorf("cluster_status uses %s", verb)
		}
	}
}

func TestResultIsStrictAndKeepsUnknowns(t *testing.T) {
	a := Actions()[0]
	data := `{"state":"ok","localNode":"N1","name":"C1","nodes":[{"name":"N1","state":"up"}],"volumes":[{"id":"v","name":"Cluster Disk 1","path":"C:\\ClusterStorage\\Volume1","sizeBytes":null,"freeBytes":null,"ownerNode":"N1","state":"online","redirected":null}],"roles":[{"groupId":"g","vmId":"","name":"web","ownerNode":"N1","state":"online"}],"cauRunning":null,"truncated":false}`
	res, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + data + `,"error":null}`)
	if err != nil || !res.OK {
		t.Fatalf("%v", err)
	}
	if !strings.Contains(string(res.Data), `"cauRunning":null`) || !strings.Contains(string(res.Data), `"redirected":null`) {
		t.Errorf("an unknown became a value: %s", res.Data)
	}
}
