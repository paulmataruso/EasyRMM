package agentproto

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"unicode/utf8"

	"github.com/paulmataruso/easyrmm/internal/registryrules"
)

// The registry editor's writes (ADR-0067, Writes, Backup and undo): a
// prepare reads what a change would touch, and a change is a list of items
// the agent checks, backs up, makes and reads back, one at a time.

// Operations of the writes.
const (
	RegOpPrepare = "prepare"
	RegOpChange  = "change"
)

// Actions of a change item.
const (
	ActCreateKey    = "create_key"
	ActSetValue     = "set_value"
	ActDeleteValue  = "delete_value"
	ActDeleteKey    = "delete_key"
	ActRestoreKey   = "restore_key"
	ActRemoveCreate = "remove_created_key"
)

// Limits of a change (ADR-0067, Backup and undo; Types, encoding and limits).
const (
	RegMaxItems       = 2000
	RegMaxValueWrite  = 512 << 10
	RegMaxTreeKeys    = 1000
	RegMaxTreeBytes   = 512 << 10
	RegChangeSeconds  = 45
	RegPrepareSeconds = 30
)

// Line types of the writes.
const (
	LineBackup  = "backup"
	LineOutcome = "outcome"
	LinePrep    = "prep"
)

// Codes of an outcome.
const (
	OutChanged      = "changed"
	OutChangedSince = "changed_since"
	OutRefused      = "refused"
	OutProtected    = "protected"
	OutDenied       = "access_denied"
	OutNotFound     = "not_found"
	OutExists       = "exists"
	OutTooLarge     = "too_large"
	OutFailed       = "failed"
	OutSkipped      = "skipped"
	OutRestored     = "restored"
	// OutUnchanged is an ensured key that was already there: made, with
	// nothing to back up and nothing to undo.
	OutUnchanged = "unchanged"
)

// RegExpect is what a change expects to find, from the prepare the person
// saw: a value's type and the SHA-256 of its data (hex), or that it is
// absent; for a key, the key's last-write time as the key line gave it.
type RegExpect struct {
	Absent    bool   `json:"absent,omitempty"`
	Type      uint32 `json:"type,omitempty"`
	SHA256    string `json:"sha256,omitempty"`
	LastWrite string `json:"lastWrite,omitempty"`
}

// RegTreeValue is one value of a backed up key.
type RegTreeValue struct {
	Name string `json:"name"`
	Type uint32 `json:"type"`
	Data string `json:"data"`
	// Masked says the value's data was not kept.
	Masked bool `json:"masked,omitempty"`
}

// RegTreeKey is one key of a backed up subtree: its path under the deleted
// key (empty for the key itself), its permissions as SDDL, and its values.
type RegTreeKey struct {
	Path   []string       `json:"path"`
	Sddl   string         `json:"sddl,omitempty"`
	Values []RegTreeValue `json:"values,omitempty"`
}

// RegItem is one change of a registry change.
type RegItem struct {
	Action string   `json:"action"`
	Path   []string `json:"path"`
	// Name is the value a value action names; "" is the default value.
	Name   *string    `json:"name,omitempty"`
	Type   uint32     `json:"type,omitempty"`
	Data   string     `json:"data,omitempty"`
	Expect *RegExpect `json:"expect,omitempty"`
	// Tree is the subtree a restore puts back.
	Tree []RegTreeKey `json:"tree,omitempty"`
	// Ensure makes a create_key that finds the key there, and a delete that
	// finds nothing to delete, a success that changes nothing (an import names
	// every key on the way to a value, and "name"=- may name a missing one).
	Ensure bool `json:"ensure,omitempty"`
}

// EditableType says whether the editor writes a value of the type.
func EditableType(t uint32) bool {
	switch t {
	case registryrules.TypeSZ, registryrules.TypeExpandSZ, registryrules.TypeMultiSZ, registryrules.TypeDWord,
		registryrules.TypeQWord, registryrules.TypeBinary:
		return true
	}
	return false
}

// CheckData says whether data is well formed for a type the editor writes:
// text types end with their NUL and hold no other and no lone surrogate, a
// DWORD has 4 bytes, a QWORD 8, a REG_MULTI_SZ has no empty item.
func CheckData(typ uint32, data []byte) error {
	if len(data) > RegMaxValueWrite {
		return fmt.Errorf("a value is at most %d KiB", RegMaxValueWrite>>10)
	}
	switch typ {
	case registryrules.TypeSZ, registryrules.TypeExpandSZ:
		if _, ok := decodeSZ(data); !ok {
			return errors.New("text must be valid, with no NUL inside it")
		}
	case registryrules.TypeMultiSZ:
		if _, ok := decodeMultiSZ(data); !ok {
			return errors.New("a list holds no empty item and no NUL inside an item")
		}
	case registryrules.TypeDWord:
		if len(data) != 4 {
			return errors.New("a REG_DWORD is 4 bytes")
		}
	case registryrules.TypeQWord:
		if len(data) != 8 {
			return errors.New("a REG_QWORD is 8 bytes")
		}
	case registryrules.TypeBinary:
	default:
		return fmt.Errorf("type %d is not one the editor writes", typ)
	}
	return nil
}

// DataSHA256 is the hex SHA-256 of a value's data.
func DataSHA256(data []byte) string {
	h := sha256.Sum256(data)
	return hex.EncodeToString(h[:])
}

// ItemData decodes an item's data.
func (it RegItem) ItemData() ([]byte, error) {
	return base64.StdEncoding.DecodeString(it.Data)
}

// Check applies the rules every item is held to, on the server and again on
// the agent. Refusals and protected paths are not errors here.
func (it RegItem) Check() error {
	bad := func(format string, a ...any) error {
		return fmt.Errorf("%w: %s", ErrRegistryInput, fmt.Sprintf(format, a...))
	}
	if err := registryrules.ValidateNames(it.Path); err != nil {
		return bad("%v", err)
	}
	valueAction := it.Action == ActSetValue || it.Action == ActDeleteValue
	if valueAction {
		if it.Name == nil {
			return bad("a value action names the value")
		}
		if err := registryrules.ValidateValueName(*it.Name); err != nil {
			return bad("%v", err)
		}
	} else if it.Name != nil {
		return bad("only a value action names a value")
	}
	if it.Action != ActSetValue && (it.Type != 0 || it.Data != "") {
		return bad("only a set carries a type and data")
	}
	switch it.Action {
	case ActCreateKey, ActRemoveCreate:
		if len(it.Path) == 0 {
			return bad("a key is created under a hive, not as one")
		}
	case ActDeleteKey, ActRestoreKey:
		if len(it.Path) == 0 {
			return bad("a hive's root is not deleted")
		}
	case ActDeleteValue:
	case ActSetValue:
		if !EditableType(it.Type) {
			return bad("type %d is not one the editor writes", it.Type)
		}
		data, err := it.ItemData()
		if err != nil {
			return bad("the data is not base64")
		}
		if err := CheckData(it.Type, data); err != nil {
			return bad("%v", err)
		}
	default:
		return bad("action %q is not known", it.Action)
	}
	if it.Ensure && it.Action != ActCreateKey && it.Action != ActDeleteValue && it.Action != ActDeleteKey {
		return bad("only a key creation or a delete is ensured")
	}
	if it.Action == ActRestoreKey {
		if len(it.Tree) == 0 || len(it.Tree) > RegMaxTreeKeys {
			return bad("a restore holds 1 to %d keys", RegMaxTreeKeys)
		}
		for _, k := range it.Tree {
			if err := registryrules.ValidateNames(k.Path); err != nil {
				return bad("%v", err)
			}
			for _, v := range k.Values {
				if registryrules.ValidateValueName(v.Name) != nil {
					return bad("a restored value's name is not valid")
				}
				if _, err := base64.StdEncoding.DecodeString(v.Data); err != nil {
					return bad("a restored value's data is not base64")
				}
			}
		}
	} else if len(it.Tree) > 0 {
		return bad("only a restore carries a tree")
	}
	if e := it.Expect; e != nil {
		if e.SHA256 != "" && (len(e.SHA256) != 64 || !utf8.ValidString(e.SHA256)) {
			return bad("the expected hash is not a SHA-256")
		}
	}
	return nil
}

// RegBackup is written before an item changes: what was there. For a value,
// its type and data, or that it did not exist; for a deleted key, its
// subtree; for a created key, that it did not exist.
type RegBackup struct {
	T       string       `json:"t"`
	I       int          `json:"i"`
	Action  string       `json:"action"`
	Path    []string     `json:"path"`
	Name    *string      `json:"name,omitempty"`
	Existed bool         `json:"existed"`
	Type    uint32       `json:"type,omitempty"`
	Size    int          `json:"size,omitempty"`
	Masked  bool         `json:"masked,omitempty"`
	Data    string       `json:"data,omitempty"`
	Tree    []RegTreeKey `json:"tree,omitempty"`
	Kernel  string       `json:"kernel,omitempty"`
}

// RegAfter is what the agent read back after an item.
type RegAfter struct {
	Existed bool   `json:"existed"`
	Type    uint32 `json:"type,omitempty"`
	Size    int    `json:"size,omitempty"`
	Masked  bool   `json:"masked,omitempty"`
	Data    string `json:"data,omitempty"`
	SHA256  string `json:"sha256,omitempty"`
}

// RegOutcome is the end of one item: made, or why not.
type RegOutcome struct {
	T       string    `json:"t"`
	I       int       `json:"i"`
	OK      bool      `json:"ok"`
	Code    string    `json:"code"`
	Message string    `json:"message,omitempty"`
	After   *RegAfter `json:"after,omitempty"`
	Kernel  string    `json:"kernel,omitempty"`
}

// RegPrep is what a prepare read about the value or key a change would touch.
type RegPrep struct {
	T      string `json:"t"`
	Exists bool   `json:"exists"`
	// Protected says writing here needs step-up and the device's name typed.
	Protected bool   `json:"protected,omitempty"`
	Why       string `json:"why,omitempty"`
	// Value: its type and size, and for one shown, the SHA-256 of its data.
	Type   uint32 `json:"type,omitempty"`
	Size   int    `json:"size,omitempty"`
	Masked bool   `json:"masked,omitempty"`
	SHA256 string `json:"sha256,omitempty"`
	// Key: its last write, and what deleting it takes with it.
	LastWrite string `json:"lastWrite,omitempty"`
	Keys      int    `json:"keys,omitempty"`
	Values    int    `json:"values,omitempty"`
	Bytes     int    `json:"bytes,omitempty"`
	// Undeletable says why the key cannot be deleted and backed up.
	Undeletable string `json:"undeletable,omitempty"`
}
