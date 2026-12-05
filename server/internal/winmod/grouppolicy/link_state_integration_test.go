//go:build integration

package grouppolicy_test

import (
	"strings"
	"testing"

	"github.com/google/uuid"
)

// getOutput is a gpo_get result for a GPO, linked at the domain root or not.
func getOutput(gpo string, root bool) string {
	link := ""
	n := "0"
	if root {
		link, n = `{"name":"corp.example","path":"corp.example","enabled":true,"enforced":false,"sensitive":true}`, "1"
	}
	return `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"id":"` + gpo + `","name":"A","status":"AllSettingsEnabled","description":"","owner":"o","created":null,"modified":null,` +
		`"computer":{"directory":1,"sysvol":1},"user":{"directory":0,"sysvol":0},"wmiFilter":"","default":false,"linkCount":` + n + `,"links":[],"reportLinks":[` + link + `],"trustees":[]},"error":null}` + "\n"
}

// A change drops the module's snapshots, so a second change right after the first used to find no record of where the GPO is linked
// and asked for a second person. What a read found is kept apart, and a GPO nobody read is told what to read.
func TestSecondChangeNeedsNoNewRead(t *testing.T) {
	f := newFx(t)
	f.unread = true
	rename := func(n string) string { return `{"id":"` + gpoID + `","newName":"` + n + `",` + why + `}` }

	// Never read: held, and the answer names what to read.
	_, err := f.run(f.admin, f.dev, "gpo_rename", rename("one"), "")
	if code(err) != "approval_required" || !strings.Contains(err.Error(), "group_policy.gpo_get") {
		t.Fatalf("a GPO nobody read: %v", err)
	}

	// Read as linked nowhere sensitive: the change runs, and so does the next one with no new read.
	read, err := f.run(f.admin, f.dev, "gpo_get", `{"id":"`+gpoID+`"}`, "")
	if err != nil {
		t.Fatal(err)
	}
	f.finish(f.dev, read, getOutput(gpoID, false))
	first, err := f.run(f.admin, f.dev, "gpo_rename", rename("one"), "")
	if err != nil {
		t.Fatalf("after a read: %v", err)
	}
	f.finish(f.dev, first, changed(zipBytes(100), gpoID, uuid.NewString()))
	if n := f.count(`SELECT count(*) FROM windows_module_snapshots WHERE device_id = $1 AND action = 'group_policy.gpo_get'`, f.dev); n != 0 {
		t.Fatalf("the change did not drop the snapshot: %d", n)
	}
	if _, err := f.run(f.admin, f.dev, "gpo_rename", rename("two"), ""); err != nil {
		t.Errorf("the second change right after the first: %v", err)
	}

	// A change to the links says where the GPO is linked now, so the next change needs no new read: unlinked from the
	// sensitive places it runs, still linked at the root it is held for a second person and says nothing about a read.
	withLinks := func(out string, sensitive bool) string {
		v := "false"
		if sensitive {
			v = "true"
		}
		return strings.Replace(out, `"versionAfter"`, `"linksSensitive":`+v+`,"versionAfter"`, 1)
	}
	link, err := f.run(f.admin, f.dev, "link_add", `{"id":"`+gpoID+`","target":"`+ouDN+`",`+why+`}`, "")
	if err != nil {
		t.Fatal(err)
	}
	f.finish(f.dev, link, withLinks(changed(zipBytes(100), gpoID, uuid.NewString()), false))
	if _, err := f.run(f.admin, f.dev, "gpo_rename", rename("three"), ""); err != nil {
		t.Errorf("the change right after a link_add: %v", err)
	}
	link, err = f.run(f.admin, f.dev, "link_add", `{"id":"`+gpoID+`","target":"`+ouDN+`",`+why+`}`, "")
	if err != nil {
		t.Fatal(err)
	}
	f.finish(f.dev, link, withLinks(changed(zipBytes(100), gpoID, uuid.NewString()), true))
	_, err = f.run(f.admin, f.dev, "gpo_rename", rename("three"), "")
	if code(err) != "approval_required" || strings.Contains(err.Error(), "group_policy.gpo_get") {
		t.Errorf("linked at the root after a link_add: %v", err)
	}
	link, err = f.run(f.admin, f.dev, "link_remove", `{"id":"`+gpoID+`","target":"`+ouDN+`","name":"A",`+why+`}`, "group_policy.link_remove:A")
	if err != nil {
		t.Fatal(err)
	}
	f.finish(f.dev, link, withLinks(changed(zipBytes(100), gpoID, uuid.NewString()), false))
	if _, err := f.run(f.admin, f.dev, "gpo_delete", `{"id":"`+gpoID+`","name":"A",`+why+`}`, "group_policy.gpo_delete:A"); err != nil {
		t.Errorf("gpo_delete right after a link_remove: %v", err)
	}

	// A GPO read as linked at the root stays held after a change, too.
	read, err = f.run(f.admin, f.dev, "gpo_get", `{"id":"`+gpoID+`"}`, "")
	if err != nil {
		t.Fatal(err)
	}
	f.finish(f.dev, read, getOutput(gpoID, true))
	if _, err := f.run(f.admin, f.dev, "gpo_rename", rename("four"), ""); code(err) != "approval_required" {
		t.Errorf("a GPO linked at the root: %v", err)
	}
}

// The list of backups needs no read of the status: the domain is also in the backups the controller took.
func TestBackupsListNeedsNoStatusRead(t *testing.T) {
	f := newFx(t)
	run, err := f.run(f.admin, f.dev, "gpo_rename", `{"id":"`+gpoID+`","newName":"b",`+why+`}`, "")
	if err != nil {
		t.Fatal(err)
	}
	f.finish(f.dev, run, changed(zipBytes(500), gpoID, uuid.NewString()))
	if n := f.count(`SELECT count(*) FROM windows_module_snapshots WHERE device_id = $1 AND action = 'group_policy.status'`, f.dev); n != 0 {
		t.Fatalf("a status snapshot is left: %d", n)
	}
	list, err := f.svc.ListBackups(f.ctx, f.admin, f.dev, nil)
	if err != nil || len(list) != 1 {
		t.Fatalf("the list of backups after a change: %v %+v", err, list)
	}
}
