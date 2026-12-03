package agentproto

import (
	"errors"
	"testing"
)

func TestInverseItemReversesEachAction(t *testing.T) {
	app := []string{"SOFTWARE", "Vendor", "App"}
	name := "Level"
	after := &RegAfter{Existed: true, Type: 4, Size: 4, SHA256: DataSHA256([]byte{9, 0, 0, 0})}

	// A key made is removed, only while empty; a key restored is deleted again.
	if u, err := InverseItem(RegItem{Action: ActCreateKey, Path: app}, RegBackup{Action: ActCreateKey}, nil, false); err != nil || u.Action != ActRemoveCreate {
		t.Errorf("%+v %v", u, err)
	}
	if u, err := InverseItem(RegItem{Action: ActRestoreKey, Path: app}, RegBackup{Action: ActRestoreKey}, nil, false); err != nil || u.Action != ActDeleteKey {
		t.Errorf("%+v %v", u, err)
	}

	// A value that was there is set back, expecting what the change left; with
	// anyway it expects nothing.
	b := RegBackup{Action: ActSetValue, Name: &name, Existed: true, Type: 4, Size: 4, Data: "AQAAAA=="}
	u, err := InverseItem(RegItem{Action: ActSetValue, Path: app, Name: &name}, b, after, false)
	if err != nil || u.Action != ActSetValue || u.Data != "AQAAAA==" || u.Expect == nil || u.Expect.SHA256 != after.SHA256 {
		t.Fatalf("%+v %v", u, err)
	}
	if u, _ := InverseItem(RegItem{Action: ActSetValue, Path: app, Name: &name}, b, after, true); u.Expect != nil {
		t.Errorf("undo anyway still expects: %+v", u.Expect)
	}
	// A value that was not there is deleted, expecting what the change wrote; a
	// value deleted is expected to be absent when it is set back.
	nb := RegBackup{Action: ActSetValue, Name: &name}
	if u, _ := InverseItem(RegItem{Action: ActSetValue, Path: app, Name: &name}, nb, after, false); u.Action != ActDeleteValue || u.Expect == nil {
		t.Errorf("%+v", u)
	}
	db := RegBackup{Action: ActDeleteValue, Name: &name, Existed: true, Type: 3, Data: "AQ=="}
	if u, _ := InverseItem(RegItem{Action: ActDeleteValue, Path: app, Name: &name}, db, &RegAfter{}, false); u.Action != ActSetValue || u.Expect == nil || !u.Expect.Absent {
		t.Errorf("%+v", u)
	}

	// A masked value: its data in the backup goes back as it is (the agent
	// rolling back), a reference goes back as a reference (the server's undo),
	// and neither is not kept.
	mb := RegBackup{Action: ActSetValue, Name: &name, Existed: true, Type: 1, Masked: true, Data: "cAA="}
	if u, err := InverseItem(RegItem{Action: ActSetValue, Path: app, Name: &name}, mb, nil, true); err != nil || u.Data != "cAA=" || u.DataRef != "" {
		t.Errorf("%+v %v", u, err)
	}
	mb = RegBackup{Action: ActSetValue, Name: &name, Existed: true, Type: 1, Masked: true, Ref: "ref-1"}
	if u, err := InverseItem(RegItem{Action: ActSetValue, Path: app, Name: &name}, mb, nil, true); err != nil || u.Data != "" || u.DataRef != "ref-1" {
		t.Errorf("%+v %v", u, err)
	}
	mb = RegBackup{Action: ActSetValue, Name: &name, Existed: true, Type: 1, Masked: true}
	if _, err := InverseItem(RegItem{Action: ActSetValue, Path: app, Name: &name}, mb, nil, true); !errors.Is(err, ErrNotKept) {
		t.Errorf("a masked value with no data: %v", err)
	}

	// A deleted key is restored from its tree; a masked value in it goes back
	// when it carries its data or a reference, and refuses the undo when it does not.
	tree := []RegTreeKey{{Path: []string{}, Values: []RegTreeValue{{Name: "Password", Type: 1, Masked: true, Data: "cAA="}, {Name: "Token", Type: 1, Masked: true, Ref: "ref-2"}}}}
	kb := RegBackup{Action: ActDeleteKey, Existed: true, Tree: tree}
	u, err = InverseItem(RegItem{Action: ActDeleteKey, Path: app}, kb, nil, false)
	if err != nil || u.Action != ActRestoreKey || u.Tree[0].Values[0].Masked || !u.Tree[0].Values[1].Masked || u.Tree[0].Values[1].Ref != "ref-2" {
		t.Fatalf("%+v %v", u, err)
	}
	if tree[0].Values[0].Masked != true {
		t.Error("the backup was changed")
	}
	tree[0].Values[1].Ref = ""
	if _, err := InverseItem(RegItem{Action: ActDeleteKey, Path: app}, RegBackup{Action: ActDeleteKey, Existed: true, Tree: tree[:1]}, nil, false); err != nil {
		// Token has neither data nor reference.
		if !errors.Is(err, ErrNotKept) {
			t.Errorf("%v", err)
		}
	} else {
		t.Error("a masked value that was not kept was put back")
	}
	if _, err := InverseItem(RegItem{Action: ActDeleteKey, Path: app}, RegBackup{Action: ActDeleteKey}, nil, false); err == nil {
		t.Error("a deleted key without a backup")
	}
	if _, err := InverseItem(RegItem{Action: ActSetValue, Path: app, Name: &name}, RegBackup{Action: ActDeleteValue}, nil, false); err == nil {
		t.Error("a backup of another action")
	}
}

func TestReferencesAreOnlyForAnUndoTheServerExpands(t *testing.T) {
	name := "ApiToken"
	it := RegItem{Action: ActSetValue, Path: []string{"SOFTWARE", "V"}, Name: &name, Type: 1, DataRef: "ref"}
	if err := it.Check(); err != nil {
		t.Errorf("an item with a reference: %v", err)
	}
	both := it
	both.Data = "cAA="
	if both.Check() == nil {
		t.Error("data and a reference together")
	}
	del := RegItem{Action: ActDeleteValue, Path: []string{"SOFTWARE", "V"}, Name: &name, DataRef: "ref"}
	if del.Check() == nil {
		t.Error("a reference on a delete")
	}
	in := RegistryInput{V: 2, Op: RegOpChange, Hive: "HKLM", View: "64", Path: []string{}, Items: []RegItem{it}}
	if !in.Unresolved() {
		t.Error("a reference is not resolved")
	}
	in.Items = []RegItem{{Action: ActRestoreKey, Path: []string{"SOFTWARE", "V"}, Tree: []RegTreeKey{{Path: []string{}, Values: []RegTreeValue{{Name: "a", Masked: true, Ref: "r"}}}}}}
	if !in.Unresolved() {
		t.Error("a reference in a tree is not resolved")
	}
	in.Items[0].Tree[0].Values[0].Ref = ""
	if in.Unresolved() {
		t.Error("an input without a reference is unresolved")
	}
}

func TestRevealAndPreviewInputs(t *testing.T) {
	name := "ApiToken"
	reveal := RegistryInput{V: 2, Op: RegOpReveal, Hive: "HKLM", View: "64", Path: []string{"SOFTWARE", "V"}, ValueName: &name}
	if err := reveal.Check(); err != nil {
		t.Errorf("a reveal: %v", err)
	}
	reveal.V = 1
	if reveal.Check() == nil {
		t.Error("a reveal is version 2")
	}
	reveal.V, reveal.ValueName = 2, nil
	if reveal.Check() == nil {
		t.Error("a reveal names a value")
	}

	sha := DataSHA256([]byte{1})
	p := RegistryInput{V: 2, Op: RegOpPreview, Hive: "HKLM", View: "64", Path: []string{}, Preview: []RegPreviewItem{
		{Action: ActCreateKey, Path: []string{"SOFTWARE", "V"}},
		{Action: ActSetValue, Path: []string{"SOFTWARE", "V"}, Name: &name, Type: 1, SHA256: sha},
		{Action: ActDeleteValue, Path: []string{"SOFTWARE", "V"}, Name: &name},
		{Action: ActDeleteKey, Path: []string{"SOFTWARE", "V"}},
	}}
	if err := p.Check(); err != nil {
		t.Errorf("a preview: %v", err)
	}
	bad := []RegPreviewItem{
		{Action: ActCreateKey, Path: []string{}},
		{Action: ActCreateKey, Path: []string{"A"}, Name: &name},
		{Action: ActSetValue, Path: []string{"A"}, Type: 1, SHA256: sha},
		{Action: ActSetValue, Path: []string{"A"}, Name: &name, Type: 6, SHA256: sha},
		{Action: ActSetValue, Path: []string{"A"}, Name: &name, Type: 1, SHA256: "short"},
		{Action: ActDeleteValue, Path: []string{"A"}, Name: &name, Type: 1},
		{Action: ActRestoreKey, Path: []string{"A"}},
		{Action: ActCreateKey, Path: []string{"A\x00"}},
		{Action: ActDeleteValue, Path: []string{"A"}, Name: ptrTo("a\x00b")},
	}
	for i, it := range bad {
		q := p
		q.Preview = []RegPreviewItem{it}
		if q.Check() == nil {
			t.Errorf("bad preview item %d passes: %+v", i, it)
		}
	}
	q := p
	q.Preview = nil
	if q.Check() == nil {
		t.Error("a preview of nothing")
	}
	q = p
	q.Path = []string{"SOFTWARE"}
	if q.Check() == nil {
		t.Error("a preview names its keys in its items")
	}
	q = reveal
	q.ValueName, q.Preview = &name, p.Preview
	if q.Check() == nil {
		t.Error("only a preview carries preview items")
	}
}

func ptrTo(s string) *string { return &s }

func TestOnlyAPrepareCanLeaveOutItsWarnings(t *testing.T) {
	name := "Level"
	p := RegistryInput{V: 2, Op: RegOpPrepare, Hive: "HKLM", View: "64", Path: []string{"SOFTWARE", "V"}, ValueName: &name, SkipWarnings: true}
	if err := p.Check(); err != nil {
		t.Errorf("a prepare without warnings: %v", err)
	}
	p.Op = RegOpReveal
	if p.Check() == nil {
		t.Error("a reveal that skips warnings")
	}
}

func TestRollbackAndDiffLinesParse(t *testing.T) {
	lines := [][]byte{
		[]byte(`{"t":"begin","v":1,"op":"change","hive":"HKLM","view":"64","path":[],"rules":1,"agentVersion":"1"}`),
		[]byte(`{"t":"diff","i":0,"state":"added","owner":"owner","policy":"P","hardening":"autoplay"}`),
		[]byte(`{"t":"rollback","i":2,"ok":false,"message":"changed since"}`),
		[]byte(`{"t":"end","complete":true,"elapsedMs":1}`),
	}
	res, err := ParseRegistryLines(lines)
	if err != nil || len(res.Diffs) != 1 || res.Diffs[0].Policy != "P" || len(res.Rollbacks) != 1 || res.Rollbacks[0].OK {
		t.Fatalf("%+v %v", res, err)
	}
	lines[1] = []byte(`{"t":"diff","i":0,"state":"added","data":"secret"}`)
	if _, err := ParseRegistryLines(lines); err == nil {
		t.Error("a diff line with a field it does not have")
	}
}
