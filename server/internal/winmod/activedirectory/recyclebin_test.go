package activedirectory

import (
	"encoding/json"
	"testing"
)

// The cursor of the deleted-object list is a time and a GUID and nothing else; turning the Recycle Bin on names the
// forest; a restore names a GUID.
func TestRecycleBinParameters(t *testing.T) {
	c := catalog(t)
	list, _ := c.Lookup("active_directory.recyclebin_list")
	if _, err := list.Validate(json.RawMessage(`{"after":"20261126050000|00000000-0000-0000-0000-000000000001","kind":"ou"}`)); err != nil {
		t.Error(err)
	}
	for _, bad := range []string{`{"after":"x"}`, `{"after":"20261126050000|1)(objectClass=*"}`, `{"kind":"printer"}`} {
		if _, err := list.Validate(json.RawMessage(bad)); err == nil {
			t.Errorf("%s was accepted", bad)
		}
	}
	restore, _ := c.Lookup("active_directory.recyclebin_restore")
	for _, bad := range []string{`{}`, `{"id":"ann"}`, `{"id":"00000000-0000-0000-0000-000000000001","targetOu":"OU=a,DC=x;calc"}`} {
		if _, err := restore.Validate(json.RawMessage(bad)); err == nil {
			t.Errorf("%s was accepted", bad)
		}
	}
	enable, _ := c.Lookup("active_directory.recyclebin_enable")
	if _, err := enable.Validate(json.RawMessage(`{}`)); err == nil {
		t.Error("enabling without the forest's name was accepted")
	}
}
