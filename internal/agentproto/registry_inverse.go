package agentproto

import (
	"errors"
	"slices"
)

// ErrNotKept is a backup that cannot put a value back because it was never
// kept: a masked value's data from an agent that did not send it.
var ErrNotKept = errors.New("a masked value's data was not kept, so it cannot be put back")

// InverseItem is the item that puts back what an item did, from the item,
// its backup and what the agent read back after it. Unless anyway, it
// expects the state the change left. It is the one place that knows how a
// change is reversed: undo on the server builds from stored backups (a masked
// value's data is a reference there), and an import that fails builds from
// the backups the agent keeps in memory (the data is in them).
func InverseItem(it RegItem, b RegBackup, after *RegAfter, anyway bool) (RegItem, error) {
	if b.Action != it.Action {
		return RegItem{}, errors.New("a backup does not belong to its item")
	}
	u := RegItem{Path: it.Path}
	switch it.Action {
	case ActCreateKey:
		u.Action = ActRemoveCreate
	case ActRestoreKey:
		u.Action = ActDeleteKey
	case ActDeleteKey, ActRemoveCreate:
		if !b.Existed || len(b.Tree) == 0 {
			return RegItem{}, errors.New("a deleted key's backup is missing")
		}
		u.Action = ActRestoreKey
		u.Tree = make([]RegTreeKey, len(b.Tree))
		for i, k := range b.Tree {
			k.Values = slices.Clone(k.Values)
			for j, v := range k.Values {
				if v.Masked && v.Ref == "" && v.Data == "" {
					return RegItem{}, ErrNotKept
				}
				if v.Masked && v.Data != "" {
					k.Values[j].Masked = false // the data is here: it is put back
				}
			}
			u.Tree[i] = k
		}
	case ActSetValue, ActDeleteValue:
		u.Name = it.Name
		var expect *RegExpect
		if after != nil {
			switch {
			case !after.Existed:
				expect = &RegExpect{Absent: true}
			case after.SHA256 != "":
				expect = &RegExpect{Type: after.Type, SHA256: after.SHA256}
			}
		}
		if b.Existed {
			u.Action, u.Type, u.Data = ActSetValue, b.Type, b.Data
			if b.Masked {
				switch {
				case b.Data != "":
				case b.Ref != "":
					u.DataRef = b.Ref
				default:
					return RegItem{}, ErrNotKept
				}
			}
		} else {
			u.Action = ActDeleteValue
		}
		if !anyway {
			u.Expect = expect
		}
	}
	return u, nil
}
