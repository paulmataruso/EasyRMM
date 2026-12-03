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
	// RegOpReveal reads one masked value whole, for the masked store: the
	// agent sends its data once, the server keeps it apart and the console
	// asks for it through a function that records the reveal.
	RegOpReveal = "reveal"
	// RegOpPreview compares what an import would do with what the computer
	// holds, item by item, and changes nothing.
	RegOpPreview = "preview"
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
	// LineDiff is one item of a preview: what the import would do to it.
	LineDiff = "diff"
	// LineRollback follows an item that was made and then put back, because
	// a later item of an import was not made.
	LineRollback = "rollback"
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
	// OutRolledBack is an item that was made and put back again by the run
	// itself, after a later item of an import failed.
	OutRolledBack = "rolled_back"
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
	// Masked says the value's data is a masked value's. The agent sends it
	// in Data; the server moves it into the masked store and keeps Ref.
	// A masked value with neither was not kept (an older agent).
	Masked bool   `json:"masked,omitempty"`
	Ref    string `json:"ref,omitempty"`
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
	// DataRef names a masked value's data in the masked store: an undo holds
	// it in place of the data, and the claim puts the data in the signed
	// payload. The agent refuses an item that still has one.
	DataRef string `json:"dataRef,omitempty"`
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
		registryrules.TypeQWord, registryrules.TypeBinary, registryrules.TypeNone:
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
	case registryrules.TypeBinary, registryrules.TypeNone:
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
		if it.DataRef != "" {
			if it.Data != "" || len(it.DataRef) > 36 {
				return bad("a masked value's data is given by its reference or by itself, not both")
			}
			break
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
	if it.DataRef != "" && it.Action != ActSetValue {
		return bad("only a set carries a data reference")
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
	T       string   `json:"t"`
	I       int      `json:"i"`
	Action  string   `json:"action"`
	Path    []string `json:"path"`
	Name    *string  `json:"name,omitempty"`
	Existed bool     `json:"existed"`
	Type    uint32   `json:"type,omitempty"`
	Size    int      `json:"size,omitempty"`
	Masked  bool     `json:"masked,omitempty"`
	Data    string   `json:"data,omitempty"`
	// Ref names a masked value's data in the masked store, put there by the
	// server in place of Data.
	Ref    string       `json:"ref,omitempty"`
	Tree   []RegTreeKey `json:"tree,omitempty"`
	Kernel string       `json:"kernel,omitempty"`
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
	// Owner says who sets the value (or the values under the key) besides
	// EasyRMM: Group Policy and the like, from the one reader of ADR-0054.
	// Nil where the reader was not asked (not under HKLM).
	Owner *RegOwner `json:"owner,omitempty"`
	// Hardening names the Windows hardening module whose manifest lists the
	// value (or a value under the key); changing it leaves hardening's undo
	// for it.
	Hardening string `json:"hardening,omitempty"`
}

// RegOwner is the reader's answer for the values a prepare touches.
type RegOwner struct {
	// Result is owner, none or cannot_tell (winpolicy's three results), for
	// the worst answer among the values asked about.
	Result string `json:"result"`
	Owner  string `json:"owner,omitempty"`
	Policy string `json:"policy,omitempty"`
	// Reasons are winpolicy's fixed codes for a cannot_tell.
	Reasons []string `json:"reasons,omitempty"`
	// Note says why the reader could not run, or that it ran short.
	Note string `json:"note,omitempty"`
	// Asked is how many values the reader was asked about; Owned how many
	// have an owner.
	Asked int `json:"asked,omitempty"`
	Owned int `json:"owned,omitempty"`
}

// RegRollback is written after an item made earlier is put back because a
// later item of an import was not made.
type RegRollback struct {
	T       string `json:"t"`
	I       int    `json:"i"`
	OK      bool   `json:"ok"`
	Message string `json:"message,omitempty"`
}

// States of a previewed item.
const (
	DiffAdded     = "added"
	DiffChanged   = "changed"
	DiffDeleted   = "deleted"
	DiffUnchanged = "unchanged"
	// DiffUnknown is an item the agent could not compare; the message says why.
	DiffUnknown = "unknown"
	DiffRefused = "refused"
)

// RegPreviewItem is one operation of an import, as a preview compares it: the
// action, where, and for a set the type and the SHA-256 of the data it would
// write, never the data.
type RegPreviewItem struct {
	Action string   `json:"action"`
	Path   []string `json:"path"`
	Name   *string  `json:"name,omitempty"`
	Type   uint32   `json:"type,omitempty"`
	SHA256 string   `json:"sha256,omitempty"`
}

// Check applies the rules of an item of a preview.
func (it RegPreviewItem) Check() error {
	bad := func(format string, a ...any) error {
		return fmt.Errorf("%w: %s", ErrRegistryInput, fmt.Sprintf(format, a...))
	}
	if err := registryrules.ValidateNames(it.Path); err != nil {
		return bad("%v", err)
	}
	value := it.Action == ActSetValue || it.Action == ActDeleteValue
	switch it.Action {
	case ActCreateKey, ActDeleteKey:
		if len(it.Path) == 0 {
			return bad("a key is previewed below a hive")
		}
	case ActSetValue, ActDeleteValue:
	default:
		return bad("action %q is not one a preview takes", it.Action)
	}
	if value != (it.Name != nil) {
		return bad("only a value action names a value")
	}
	if it.Name != nil {
		if err := registryrules.ValidateValueName(*it.Name); err != nil {
			return bad("%v", err)
		}
	}
	if it.Action == ActSetValue {
		if !EditableType(it.Type) {
			return bad("type %d is not one the editor writes", it.Type)
		}
		if len(it.SHA256) != 64 {
			return bad("a set carries the SHA-256 of its data")
		}
	} else if it.Type != 0 || it.SHA256 != "" {
		return bad("only a set carries a type and a hash")
	}
	return nil
}

// RegDiff is a preview's line for one item.
type RegDiff struct {
	T       string `json:"t"`
	I       int    `json:"i"`
	State   string `json:"state"`
	Message string `json:"message,omitempty"`
	// Type and Size are what a value holds now.
	Type      uint32 `json:"type,omitempty"`
	Size      int    `json:"size,omitempty"`
	Protected bool   `json:"protected,omitempty"`
	Why       string `json:"why,omitempty"`
	// Owner is the reader's answer for a value under HKLM when it is an owner
	// or cannot tell; Policy names the owner's policy.
	Owner     string `json:"owner,omitempty"`
	Policy    string `json:"policy,omitempty"`
	Hardening string `json:"hardening,omitempty"`
}
