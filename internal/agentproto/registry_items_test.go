package agentproto

import (
	"encoding/base64"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/registryrules"
)

func TestItemChecks(t *testing.T) {
	n, data := "x", base64.StdEncoding.EncodeToString([]byte{1, 0, 0, 0})
	tree := []RegTreeKey{{Path: []string{}, Sddl: "D:", Values: []RegTreeValue{{Name: "v", Type: 4, Data: data}}}, {Path: []string{"Sub"}}}
	good := []RegItem{
		{Action: ActCreateKey, Path: []string{"a"}},
		{Action: ActRemoveCreate, Path: []string{"a"}},
		{Action: ActDeleteKey, Path: []string{"a", "b"}},
		{Action: ActDeleteValue, Path: []string{"a"}, Name: &n},
		{Action: ActSetValue, Path: []string{"a"}, Name: &n, Type: 4, Data: data, Expect: &RegExpect{Type: 4, SHA256: DataSHA256([]byte{1, 0, 0, 0}), LastWrite: "2026-11-01T00:00:00Z"}},
		{Action: ActRestoreKey, Path: []string{"a"}, Tree: tree},
	}
	for _, it := range good {
		if err := it.Check(); err != nil {
			t.Errorf("%+v: %v", it, err)
		}
	}
	long := strings.Repeat("x", registryrules.MaxValueNameChars+1)
	good = append(good, RegItem{Action: ActDeleteValue, Path: []string{"a"}, Name: &n, Ensure: true}, RegItem{Action: ActDeleteKey, Path: []string{"a"}, Ensure: true})
	for _, it := range good[len(good)-2:] {
		if err := it.Check(); err != nil {
			t.Errorf("an ensured delete: %v", err)
		}
	}
	bad := []RegItem{
		{Action: ActSetValue, Path: []string{"a"}, Name: &n, Type: 4, Data: data, Ensure: true},
		{Action: ActSetValue, Path: []string{"a"}, Type: 4, Data: data},
		{Action: ActCreateKey, Path: []string{"a"}, Name: &n},
		{Action: ActSetValue, Path: []string{"a"}, Name: &n, Type: 6, Data: data},
		{Action: ActSetValue, Path: []string{"a"}, Name: &n, Type: 4, Data: "AQ=="},
		{Action: "rename", Path: []string{"a"}},
		{Action: ActCreateKey, Path: []string{}},
		{Action: ActSetValue, Path: []string{"a"}, Name: &long, Type: 4, Data: data},
		{Action: ActSetValue, Path: []string{"a"}, Name: &n, Type: 4, Data: "***"},
		{Action: ActDeleteValue, Path: []string{"a", ""}, Name: &n},
		{Action: ActDeleteValue, Path: []string{"a"}, Name: &n, Type: 4},
		{Action: ActDeleteKey, Path: []string{}},
		{Action: ActRemoveCreate, Path: []string{}},
		{Action: ActRestoreKey, Path: []string{"a"}},
		{Action: ActRestoreKey, Path: []string{"a"}, Tree: make([]RegTreeKey, RegMaxTreeKeys+1)},
		{Action: ActRestoreKey, Path: []string{"a"}, Tree: []RegTreeKey{{Path: []string{""}}}},
		{Action: ActRestoreKey, Path: []string{"a"}, Tree: []RegTreeKey{{Path: []string{}, Values: []RegTreeValue{{Name: "v", Data: "***"}}}}},
		{Action: ActRestoreKey, Path: []string{"a"}, Tree: []RegTreeKey{{Path: []string{}, Values: []RegTreeValue{{Name: long, Data: data}}}}},
		{Action: ActCreateKey, Path: []string{"a"}, Tree: tree},
		{Action: ActCreateKey, Path: []string{"a"}, Expect: &RegExpect{SHA256: "abc"}},
	}
	for i, it := range bad {
		if it.Check() == nil {
			t.Errorf("bad item %d passes: %+v", i, it)
		}
	}
	if !EditableType(1) || !EditableType(11) || !EditableType(0) || EditableType(6) || EditableType(8) {
		t.Error("the editable types are the six and REG_NONE, which an import writes")
	}
	if len(DataSHA256(nil)) != 64 {
		t.Error("a hex SHA-256")
	}
}
