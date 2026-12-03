//go:build integration

package grouppolicy_test

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"testing"

	"github.com/google/uuid"

	. "github.com/paulmataruso/easyrmm/server/internal/winmod/grouppolicy" //nolint:revive // the tests read as the package's own
)

// The firewall actions run through the same gates as every change: a Technician reads and cannot change, a GPO never read or a Default
// policy needs a second person, and a change is audited with its before and after and keeps a backup.
func TestFirewallChangesRunThroughTheSameGates(t *testing.T) {
	f := newFx(t)
	f.unread = true
	set := `{"id":"` + gpoID + `","displayName":"Allow WinRM","direction":"Inbound","action":"Allow","protocol":"TCP","localPort":"5985",` + why + `}`
	if _, err := f.run(f.admin, f.dev, "fw_rule_set", set, ""); code(err) != "approval_required" {
		t.Errorf("a firewall change of a GPO never read: %v", err)
	}
	f.unread = false
	if _, err := f.run(f.tech, f.dev, "fw_list", `{"id":"`+gpoID+`"}`, ""); err != nil {
		t.Errorf("a Technician listing: %v", err)
	}
	if _, err := f.run(f.ro, f.dev, "fw_list", `{"id":"`+gpoID+`"}`, ""); err == nil {
		t.Error("Read-Only listed a GPO's firewall")
	}
	remove := `{"id":"` + gpoID + `","ruleName":"{1A2B}",` + why + `}`
	profile := `{"id":"` + gpoID + `","profileName":"Public","inbound":"Block",` + why + `}`
	for action, params := range map[string]string{"fw_rule_set": set, "fw_rule_remove": remove, "fw_profile_set": profile} {
		if _, err := f.run(f.tech, f.dev, action, params, ""); err == nil {
			t.Errorf("a Technician ran %s", action)
		}
	}
	dp := `{"id":"` + DefaultDomainPolicyID + `","displayName":"Allow WinRM","direction":"Inbound","action":"Allow",` + why + `,"confirmName":"Default Domain Policy"}`
	if _, err := f.run(f.admin, f.dev, "fw_rule_set", dp, ""); code(err) != "approval_required" {
		t.Errorf("a firewall change of the Default Domain Policy: %v", err)
	}
	run, err := f.run(f.admin, f.dev, "fw_rule_set", set, "")
	if err != nil {
		t.Fatal(err)
	}
	zipRaw := zipBytes(2600)
	sum := sha256.Sum256(zipRaw)
	bid := uuid.NewString()
	f.finish(f.dev, run, `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"summary":"Saved the firewall rule Allow WinRM in A.","before":{"rule":"not there"},"after":{"rule":"Allow Inbound TCP enabled"},`+
		`"gpoId":"`+gpoID+`","gpoName":"A","backup":{"backupId":"`+bid+`","domain":"corp.example","gpoId":"`+gpoID+`","gpoName":"A","size":2600,"sha256":"`+hex.EncodeToString(sum[:])+`",`+
		`"computer":{"directory":3,"sysvol":3},"user":{"directory":0,"sysvol":0},"zip":"`+base64.StdEncoding.EncodeToString(zipRaw)+`"},`+
		`"versionBefore":{"computer":{"directory":3,"sysvol":3},"user":{"directory":0,"sysvol":0}},"versionAfter":{"computer":{"directory":4,"sysvol":4},"user":{"directory":0,"sysvol":0}}},"error":null}`+"\n")
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'winmod.group_policy.fw_rule_set.change' AND details->>'diff' LIKE '%not there%' AND details->>'diff' LIKE '%Allow Inbound TCP enabled%'`); n != 1 {
		t.Errorf("the firewall change's audit row: %d", n)
	}
	if n := f.count(`SELECT count(*) FROM gpo_backups WHERE gpo_id = $1 AND action = 'group_policy.fw_rule_set'`, gpoID); n != 1 {
		t.Errorf("the backup before the change: %d", n)
	}
}
