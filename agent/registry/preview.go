package registry

import (
	"errors"
	"slices"
	"strings"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/registryrules"
	"github.com/paulmataruso/easyrmm/internal/winpolicy"
)

// preview compares what an import would do with what the computer holds, item
// by item (ADR-0067, Import): added, changed, deleted or unchanged, with the
// protected keys and the owner and hardening warnings of a prepare. It reads
// only, and writes no backup: nothing changes.
func (e *engine) preview() error {
	diffs := make([]agentproto.RegDiff, len(e.in.Preview))
	var asked []OwnerValue
	askedAt := map[int]int{}
	for i, it := range e.in.Preview {
		d := agentproto.RegDiff{T: agentproto.LineDiff, I: i}
		var base string
		if e.expired() {
			d.State, d.Message = agentproto.DiffUnknown, "The time for this preview ran out before this item."
		} else {
			base = e.diffItem(it, &d)
		}
		diffs[i] = d
		if base != "" && it.Name != nil && d.State != agentproto.DiffUnchanged && d.State != agentproto.DiffUnknown && len(asked) < maxOwnerValues {
			askedAt[i] = len(asked)
			asked = append(asked, OwnerValue{Path: base, Name: *it.Name})
		}
	}
	var answers []OwnerAnswer
	var note string
	if len(asked) > 0 {
		if e.o.Owners == nil {
			note = "The ownership reader is not available on this agent."
		} else {
			answers, note = e.o.Owners(asked)
		}
	}
	var manifest []byte
	if e.o.Manifest != nil {
		manifest, _ = e.o.Manifest()
	}
	for i := range diffs {
		d := &diffs[i]
		if at, ok := askedAt[i]; ok {
			switch {
			case len(answers) != len(asked):
				d.Owner = winpolicy.ResultCannotTell
				if d.Message == "" {
					d.Message = note
				}
			case answers[at].Result != winpolicy.ResultNone:
				d.Owner, d.Policy = answers[at].Result, answers[at].Policy
			}
		}
		if len(manifest) > 0 && e.in.Preview[i].Name != nil {
			if base := askedPath(asked, askedAt, i); base != "" {
				d.Hardening = HardeningModule(manifest, base, e.in.Preview[i].Name)
			}
		}
		if err := e.w.put(*d); err != nil {
			return err
		}
	}
	return nil
}

func askedPath(asked []OwnerValue, at map[int]int, i int) string {
	if j, ok := at[i]; ok {
		return asked[j].Path
	}
	return ""
}

// diffItem fills one item's line and returns the HKLM path of the key it acts
// on for the ownership reader ("" when it is not under HKLM or not a value).
func (e *engine) diffItem(it agentproto.RegPreviewItem, d *agentproto.RegDiff) string {
	h := registryrules.Hive(e.in.Hive)
	if r := registryrules.CheckWith(h, e.view, it.Path, e.extra); r != nil {
		d.State, d.Message = agentproto.DiffRefused, "Refused by EasyRMM: "+r.Rule+"."
		return ""
	}
	deleting := it.Action == agentproto.ActDeleteKey
	if why := e.protectedReason(it.Path, nil, deleting); why != "" {
		d.Protected, d.Why = true, why
	}
	keyPath, child := it.Path, ""
	if it.Action == agentproto.ActCreateKey || it.Action == agentproto.ActDeleteKey {
		keyPath, child = it.Path[:len(it.Path)-1], it.Path[len(it.Path)-1]
	}
	rh, rnames := registryrules.Resolve(h, slices.Clone(keyPath))
	k, err := e.openPath(rh, rnames, 0)
	if err != nil {
		var f *failure
		if errors.As(err, &f) && f.code == agentproto.ErrCodeNotFound {
			// Nothing is there: a create or a set adds, a delete changes nothing.
			if it.Action == agentproto.ActCreateKey || it.Action == agentproto.ActSetValue {
				d.State = agentproto.DiffAdded
			} else {
				d.State = agentproto.DiffUnchanged
			}
			if it.Name != nil && h == registryrules.HKLM && e.view == registryrules.View64 {
				return "HKLM\\" + strings.Join(keyPath, "\\")
			}
			return ""
		}
		d.State, d.Message = agentproto.DiffUnknown, "It could not be read: "+err.Error()
		if f != nil {
			d.Message = f.msg
		}
		return ""
	}
	defer k.Close()
	if why := e.protectedReason(it.Path, k, deleting); why != "" {
		d.Protected, d.Why = true, why
	}
	base := ""
	switch it.Action {
	case agentproto.ActCreateKey, agentproto.ActDeleteKey:
		c, err := k.OpenChild(child)
		exists := err == nil
		if exists {
			c.Close()
		} else if !errors.Is(err, ErrNotFound) {
			d.State, d.Message = agentproto.DiffUnknown, "It could not be read: "+err.Error()
			return ""
		}
		switch {
		case it.Action == agentproto.ActCreateKey && exists, it.Action == agentproto.ActDeleteKey && !exists:
			d.State = agentproto.DiffUnchanged
		case it.Action == agentproto.ActCreateKey:
			d.State = agentproto.DiffAdded
		default:
			d.State = agentproto.DiffDeleted
		}
		return ""
	}
	base = hklmPath(k.Kernel())
	typ, size, err := k.ValueInfo(*it.Name)
	switch {
	case errors.Is(err, ErrNotFound):
		if it.Action == agentproto.ActSetValue {
			d.State = agentproto.DiffAdded
		} else {
			d.State = agentproto.DiffUnchanged
		}
	case err != nil:
		d.State, d.Message = agentproto.DiffUnknown, "The value could not be read: "+err.Error()
	case it.Action == agentproto.ActDeleteValue:
		d.State, d.Type, d.Size = agentproto.DiffDeleted, typ, size
	default:
		d.Type, d.Size = typ, size
		_, data, rerr := k.ReadValue(*it.Name)
		switch {
		case rerr != nil:
			d.State, d.Message = agentproto.DiffUnknown, "The value could not be read: "+rerr.Error()
		case typ == it.Type && agentproto.DataSHA256(data) == it.SHA256:
			d.State = agentproto.DiffUnchanged
		default:
			d.State = agentproto.DiffChanged
		}
	}
	return base
}
