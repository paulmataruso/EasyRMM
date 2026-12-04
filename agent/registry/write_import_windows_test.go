//go:build windows

package registry

import (
	"strings"
	"testing"

	"golang.org/x/sys/windows/registry"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/registryrules"
)

// What an import does on a real Windows: keys made only when missing, a
// delete of nothing is fine, and the import stops at the first item Windows
// does not allow.
func TestRegistryImportItemsAsSystem(t *testing.T) {
	needSystem(t)
	be := backend(t)
	base := testKey(t)
	path := strings.Split(base, `\`)
	t.Cleanup(func() {
		_ = registry.DeleteKey(registry.LOCAL_MACHINE, base+`\A\B`)
		_ = registry.DeleteKey(registry.LOCAL_MACHINE, base+`\A`)
		_ = registry.DeleteKey(registry.LOCAL_MACHINE, base)
	})
	name, gone := "v", "never-there"
	items := []agentproto.RegItem{
		{Action: agentproto.ActCreateKey, Path: path[:1], Ensure: true},
		{Action: agentproto.ActCreateKey, Path: path, Ensure: true},
		{Action: agentproto.ActCreateKey, Path: append(append([]string{}, path...), "A"), Ensure: true},
		{Action: agentproto.ActSetValue, Path: append(append([]string{}, path...), "A"), Name: &name, Type: registryrules.TypeDWord, Data: b64([]byte{5, 0, 0, 0})},
		{Action: agentproto.ActDeleteValue, Path: append(append([]string{}, path...), "A"), Name: &gone, Ensure: true},
		{Action: agentproto.ActDeleteKey, Path: append(append([]string{}, path...), "NoSuchKey"), Ensure: true},
		// Windows does not allow a key to be created under a hive's own root: the import stops here.
		{Action: agentproto.ActCreateKey, Path: []string{"EasyRMMTestRootLevel"}},
		{Action: agentproto.ActSetValue, Path: path, Name: &name, Type: registryrules.TypeDWord, Data: b64([]byte{9, 0, 0, 0})},
	}
	in := agentproto.RegistryInput{V: agentproto.RegistryWriteVersion, Op: "change", Hive: "HKLM", View: "64", Path: []string{}, Items: items, Rules: registryrules.Version, StopOnError: true}
	if err := in.Check(); err != nil {
		t.Fatal(err)
	}
	res := wchangeInput(t, be, in)
	want := []string{agentproto.OutUnchanged, agentproto.OutChanged, agentproto.OutChanged, agentproto.OutChanged, agentproto.OutUnchanged, agentproto.OutUnchanged}
	for i, w := range want {
		if o := res.Outcomes[i]; !o.OK || o.Code != w {
			t.Errorf("item %d: %+v", i, o)
		}
	}
	if o := res.Outcomes[6]; o.OK {
		t.Errorf("a key at a hive's root was made: %+v", o)
		_ = registry.DeleteKey(registry.LOCAL_MACHINE, "EasyRMMTestRootLevel")
	}
	if o := res.Outcomes[7]; o.Code != agentproto.OutSkipped {
		t.Errorf("the item after the failure: %+v", o)
	}
	if _, _, ok := rawOf(t, base, "v"); ok {
		t.Error("an item after the stop was made")
	}
	// The import put back what it made: the value, then the keys it created.
	if _, _, ok := rawOf(t, base+`\A`, "v"); ok {
		t.Error("the value the import made was not put back")
	}
	if k, err := registry.OpenKey(registry.LOCAL_MACHINE, base, registry.QUERY_VALUE); err == nil {
		k.Close()
		t.Error("the key the import made was not put back")
	}
	if len(res.Rollbacks) != 3 {
		t.Errorf("rollbacks: %+v", res.Rollbacks)
	}
	for _, r := range res.Rollbacks {
		if !r.OK {
			t.Errorf("a rollback failed: %+v", r)
		}
	}
}
