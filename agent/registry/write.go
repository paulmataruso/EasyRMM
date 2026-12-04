package registry

import (
	"bufio"
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/registryrules"
)

// The registry editor's writes (ADR-0067, Writes; Backup and undo). A change
// is a list of items. For each, the agent walks to the key one name at a time
// (the same checks as a read), refuses what the rules refuse, refuses a
// protected key unless the signed input says the person stepped up and typed
// the device's name, compares what is there with what the person saw, writes
// the item's backup line and flushes it, makes the change, reads it back and
// writes the outcome. No backup, no write. Keys are opened with the access
// each step needs and no more; no privilege is enabled and no permission is
// taken or changed, except that a restore gives a deleted key its permissions
// back.

// Access is what a key is opened for.
type Access int

// The accesses a write asks for.
const (
	// AccessRead is the default: read values and subkeys, and permissions.
	AccessRead Access = iota
	// AccessSetValue sets and deletes values.
	AccessSetValue
	// AccessCreate creates subkeys.
	AccessCreate
	// AccessSecurity sets a key's permissions.
	AccessSecurity
)

// ErrExists is a key that is already there.
var ErrExists = errors.New("already exists")

// valueBytes reads a value and says whether it is there.
func valueBytes(k Key, name string) (typ uint32, data []byte, found bool, err error) {
	typ, data, err = k.ReadValue(name)
	switch {
	case errors.Is(err, ErrNotFound):
		return 0, nil, false, nil
	case err != nil:
		return 0, nil, false, err
	}
	return typ, data, true, nil
}

// protectedReason says why writing at a key needs step-up, from the path the
// person asked for and the kernel's name of the key reached; "" if it does
// not.
func (e *engine) protectedReason(path []string, k Key, deleting bool) string {
	if why := registryrules.Protected(registryrules.Hive(e.in.Hive), path, deleting); why != "" {
		return why
	}
	if k == nil {
		return ""
	}
	if h, names, err := registryrules.ParseText(k.Kernel()); err == nil {
		return registryrules.Protected(h, names, deleting)
	}
	return ""
}

// walkPlan describes a subtree of keys to delete or restore.
type treeWalk struct {
	// wantOwners makes the walk collect the values for the ownership reader.
	wantOwners bool
	owners     []ownerRef
	keys       []agentproto.RegTreeKey
	bytes      int
	vals       int
	// problem is why the subtree cannot be backed up whole.
	problem string
}

// walkTree reads a key and everything under it into a backup: every key's
// permissions and values. A link, a key that cannot be read, or a subtree past
// the bounds ends the walk with a problem, so that nothing is deleted that
// cannot be put back.
func (e *engine) walkTree(k Key, rel []string, w *treeWalk) {
	if w.problem != "" {
		return
	}
	if len(w.keys) >= agentproto.RegMaxTreeKeys {
		w.problem = fmt.Sprintf("too large to back up: more than %d keys", agentproto.RegMaxTreeKeys)
		return
	}
	sddl, err := k.SDDL()
	if err != nil {
		w.problem = "cannot be read whole: a key's permissions cannot be read"
		return
	}
	tk := agentproto.RegTreeKey{Path: slices.Clone(rel), Sddl: sddl}
	if rel == nil {
		tk.Path = []string{}
	}
	vnames, err := k.ValueNames()
	if err != nil {
		w.problem = "cannot be read whole: a key's values cannot be read"
		return
	}
	order(vnames)
	for _, n := range vnames {
		typ, data, err := k.ReadValue(n)
		if err != nil {
			w.problem = "cannot be read whole: a value cannot be read"
			return
		}
		if registryrules.ValidateValueName(n) != nil || strings.ContainsRune(n, 0) {
			w.problem = "cannot be read whole: a value has a name that cannot be kept"
			return
		}
		// A masked value's data goes in the backup too: the server moves it
		// into the masked store before it keeps the result (ADR-0067).
		v := agentproto.RegTreeValue{Name: n, Type: typ, Data: base64.StdEncoding.EncodeToString(data)}
		if registryrules.IsMasked(n, typ) {
			v.Masked = true
		}
		if w.wantOwners && len(w.owners) < maxOwnerValues {
			w.owners = append(w.owners, ownerRef{rel: slices.Clone(rel), name: n})
		}
		w.bytes += len(n) + len(v.Data) + 24
		w.vals++
		tk.Values = append(tk.Values, v)
	}
	w.bytes += len(sddl) + 16
	if w.bytes > agentproto.RegMaxTreeBytes {
		w.problem = fmt.Sprintf("too large to back up: more than %d KiB", agentproto.RegMaxTreeBytes>>10)
		return
	}
	w.keys = append(w.keys, tk)
	subs, err := k.SubkeyNames()
	if err != nil {
		w.problem = "cannot be read whole: subkeys cannot be listed"
		return
	}
	order(subs)
	for _, n := range subs {
		c, err := k.OpenChild(n)
		if err != nil {
			w.problem = "cannot be read whole: a subkey cannot be opened"
			return
		}
		if _, isLink := c.LinkTarget(); isLink {
			c.Close()
			w.problem = "holds a registry link"
			return
		}
		if f := e.kernelRefusal(c); f != nil {
			c.Close()
			w.problem = "holds a key EasyRMM refuses"
			return
		}
		e.walkTree(c, append(slices.Clone(rel), n), w)
		c.Close()
		if w.problem != "" {
			return
		}
	}
}

// deleteTree deletes the subkeys of k, deepest first, through handles it has
// checked: a link or a refused key stops it.
func (e *engine) deleteTree(k Key) error {
	subs, err := k.SubkeyNames()
	if err != nil {
		return err
	}
	for _, n := range subs {
		c, err := k.OpenChild(n)
		if err != nil {
			return err
		}
		if _, isLink := c.LinkTarget(); isLink || e.kernelRefusal(c) != nil {
			c.Close()
			return errors.New("a key that is a link, or refused, was found while deleting")
		}
		err = e.deleteTree(c)
		c.Close()
		if err != nil {
			return err
		}
		if err := k.DeleteChild(n); err != nil {
			return err
		}
	}
	return nil
}

// prepare reads what a change to a key or a value would touch.
func (e *engine) prepare() error {
	in := e.in
	p := agentproto.RegPrep{T: agentproto.LinePrep}
	if why := e.protectedReason(in.Path, nil, false); why != "" {
		p.Protected, p.Why = true, why
	}
	k, err := e.openPath(e.hive, e.names, 0)
	if err != nil {
		var f *failure
		if errors.As(err, &f) && f.code == agentproto.ErrCodeNotFound {
			// A value under a key that is not there can still be one a policy
			// will set.
			if in.ValueName != nil {
				e.warn(&p, e.typedHKLM(), e.valueRefs(e.typedHKLM(), in.ValueName), in.ValueName)
			}
			return e.w.put(p)
		}
		return err
	}
	defer k.Close()
	p.Exists = true
	base := hklmPath(k.Kernel())
	if why := e.protectedReason(in.Path, k, false); why != "" {
		p.Protected, p.Why = true, why
	}
	info, err := k.Info()
	if err != nil {
		return mapErr(err, "the key")
	}
	p.LastWrite = stamp(info.LastWrite)
	if in.ValueName != nil {
		typ, size, err := k.ValueInfo(*in.ValueName)
		switch {
		case errors.Is(err, ErrNotFound):
			p.Exists = false
		case err != nil:
			return mapErr(err, "the value")
		default:
			p.Type, p.Size = typ, size
			if registryrules.IsMasked(*in.ValueName, typ) {
				p.Masked = true
			} else if size <= agentproto.RegMaxValueWrite {
				if _, data, err := k.ReadValue(*in.ValueName); err == nil {
					p.SHA256 = agentproto.DataSHA256(data)
				}
			}
		}
		e.warn(&p, base, e.valueRefs(base, in.ValueName), in.ValueName)
		return e.w.put(p)
	}
	w := treeWalk{wantOwners: base != ""}
	e.walkTree(k, nil, &w)
	p.Keys, p.Values, p.Bytes, p.Undeletable = len(w.keys), w.vals, w.bytes, w.problem
	if why := e.protectedReason(in.Path, k, true); why != "" {
		p.Protected, p.Why = true, why
	}
	var values []OwnerValue
	for _, o := range w.owners {
		values = append(values, OwnerValue{Path: strings.Join(append([]string{base}, o.rel...), "\\"), Name: o.name})
	}
	e.warn(&p, base, values, nil)
	return e.w.put(p)
}

// valueRefs is the one value a value prepare asks the reader about.
func (e *engine) valueRefs(base string, name *string) []OwnerValue {
	if base == "" || name == nil {
		return nil
	}
	return []OwnerValue{{Path: base, Name: *name}}
}

// change makes the items of the input in order.
func (e *engine) change() error {
	stopped := false
	var made []int
	for i, it := range e.in.Items {
		if stopped {
			if err := e.outcome(i, false, agentproto.OutSkipped, "Not made: an earlier item was not made, and this change stops there.", nil, ""); err != nil {
				return err
			}
			continue
		}
		if e.expired() {
			if err := e.outcome(i, false, agentproto.OutSkipped, "The time for this change ran out before this item.", nil, ""); err != nil {
				return err
			}
			continue
		}
		if err := e.item(i, it); err != nil {
			return err
		}
		if e.lastMade {
			made = append(made, i)
		}
		stopped = e.in.StopOnError && !e.lastOK
	}
	if stopped {
		if err := e.rollback(made); err != nil {
			return err
		}
	}
	return e.finish(true)
}

// rollback puts back, last first, the items an import made before one was not
// made (ADR-0067, Import). Each is reversed from the backup kept in memory
// through the same checks as any item, expecting what the import left; the
// run's own flag lets it remove a key it created, which is protected to
// delete. Each is reported on a rollback line; an item that cannot be put back
// stays made, and says so.
func (e *engine) rollback(made []int) error {
	real := e.w
	defer func() { e.w = real }()
	e.rolling = true
	defer func() { e.rolling = false }()
	for j := len(made) - 1; j >= 0; j-- {
		i := made[j]
		ok, msg := false, ""
		inv, err := agentproto.InverseItem(e.in.Items[i], e.backups[i], e.afters[i], false)
		if err != nil {
			msg = "It could not be put back: " + err.Error() + "."
		} else {
			var buf bytes.Buffer
			e.w = &lineWriter{w: bufio.NewWriter(&buf), max: agentproto.MaxResultFile}
			ierr := e.item(i, inv)
			_ = e.w.flush()
			e.w = real
			if ierr != nil {
				return ierr
			}
			ok, msg = lastOutcome(buf.Bytes())
			if !ok {
				msg = "It could not be put back: " + msg
			}
		}
		if err := e.w.put(agentproto.RegRollback{T: agentproto.LineRollback, I: i, OK: ok, Message: msg}); err != nil {
			return err
		}
	}
	return nil
}

// lastOutcome reads the outcome an item wrote into a buffer.
func lastOutcome(b []byte) (ok bool, msg string) {
	for _, l := range agentproto.SplitResultLines(b) {
		var o agentproto.RegOutcome
		if json.Unmarshal(l, &o) == nil && o.T == agentproto.LineOutcome {
			return o.OK, o.Message
		}
	}
	return false, "no outcome was written"
}

func (e *engine) outcome(i int, ok bool, code, msg string, after *agentproto.RegAfter, kernel string) error {
	e.lastOK = ok
	if e.afters == nil {
		e.afters = map[int]*agentproto.RegAfter{}
	}
	e.afters[i] = after
	e.lastMade = ok && code != agentproto.OutUnchanged
	return e.w.put(agentproto.RegOutcome{T: agentproto.LineOutcome, I: i, OK: ok, Code: code, Message: msg, After: after, Kernel: agentproto.SafeText(kernel)})
}

// backup writes an item's backup line and flushes it: after it returns, the
// line is in the result file, whatever happens to the process.
func (e *engine) backup(b agentproto.RegBackup) error {
	b.T = agentproto.LineBackup
	if e.backups == nil {
		e.backups = map[int]agentproto.RegBackup{}
	}
	// Kept in memory as well, so that a failed import can put back what it
	// made without the server.
	if !e.rolling {
		e.backups[b.I] = b
	}
	if err := e.w.put(b); err != nil {
		return err
	}
	return e.w.flush()
}

// item makes one item. A refusal, a protected key, a changed value or a
// Windows error is the item's outcome; an error returned is the result file
// failing.
func (e *engine) item(i int, it agentproto.RegItem) error {
	h := registryrules.Hive(e.in.Hive)
	if r := registryrules.CheckWith(h, e.view, it.Path, e.extra); r != nil {
		_ = e.w.put(agentproto.RegRefused{T: agentproto.LineRefused, Path: it.Path, Rule: r.Rule})
		return e.outcome(i, false, agentproto.OutRefused, "Refused by EasyRMM: "+r.Rule+".", nil, "")
	}
	deleting := it.Action == agentproto.ActDeleteKey || it.Action == agentproto.ActRemoveCreate
	if why := e.protectedReason(it.Path, nil, deleting); why != "" && !e.in.ProtectedConfirmed && !e.rolling {
		return e.outcome(i, false, agentproto.OutProtected, "This key is protected ("+why+"): it needs step-up and the device's name typed.", nil, "")
	}
	// The key the item acts on: the parent of a key created or deleted, the
	// key itself otherwise.
	keyPath := it.Path
	switch it.Action {
	case agentproto.ActCreateKey, agentproto.ActRestoreKey, agentproto.ActDeleteKey, agentproto.ActRemoveCreate:
		keyPath = it.Path[:len(it.Path)-1]
	}
	rh, rnames := registryrules.Resolve(h, slices.Clone(keyPath))
	k, err := e.openPath(rh, rnames, 0)
	if err != nil {
		var f *failure
		if it.Ensure && deleteAction(it.Action) && errors.As(err, &f) && f.code == agentproto.ErrCodeNotFound {
			return e.outcome(i, true, agentproto.OutUnchanged, "", &agentproto.RegAfter{}, "")
		}
		return e.fail1(i, err)
	}
	defer k.Close()
	// The kernel's name shows where the write lands.
	landing := k.Kernel()
	// A key being deleted is checked through its own handle, in deleteKey.
	if why := e.protectedReason(it.Path, k, false); !deleting && why != "" && !e.in.ProtectedConfirmed && !e.rolling {
		return e.outcome(i, false, agentproto.OutProtected, "This key is protected ("+why+"): it needs step-up and the device's name typed.", nil, landing)
	}
	switch it.Action {
	case agentproto.ActSetValue:
		return e.setValue(i, it, k)
	case agentproto.ActDeleteValue:
		return e.deleteValue(i, it, k)
	case agentproto.ActCreateKey:
		return e.createKey(i, it, k)
	case agentproto.ActDeleteKey, agentproto.ActRemoveCreate:
		return e.deleteKey(i, it, k)
	case agentproto.ActRestoreKey:
		return e.restoreKey(i, it, k)
	}
	return e.outcome(i, false, agentproto.OutFailed, "That action is not known.", nil, landing)
}

func deleteAction(a string) bool {
	return a == agentproto.ActDeleteKey || a == agentproto.ActDeleteValue
}

// fail1 is an item that could not even reach its key.
func (e *engine) fail1(i int, err error) error {
	var f *failure
	if !errors.As(err, &f) {
		f = &failure{code: agentproto.OutFailed, msg: err.Error()}
	}
	code := f.code
	switch f.code {
	case agentproto.ErrCodeDenied:
		code = agentproto.OutDenied
	case agentproto.ErrCodeRefused:
		code = agentproto.OutRefused
		if f.refusal != nil {
			_ = e.w.put(agentproto.RegRefused{T: agentproto.LineRefused, Path: e.in.Items[i].Path, Rule: f.refusal.Rule, Kernel: f.kernel})
		}
	case agentproto.ErrCodeNotFound:
		code = agentproto.OutNotFound
		f.msg = "The key is not there."
	}
	return e.outcome(i, false, code, f.msg, nil, f.kernel)
}

func writeFail(err error) (string, string) {
	if errors.Is(err, ErrDenied) {
		return agentproto.OutDenied, "Windows denied the change. Nothing was forced."
	}
	if errors.Is(err, ErrExists) {
		return agentproto.OutExists, "The key is already there."
	}
	if errors.Is(err, ErrNotFound) {
		return agentproto.OutNotFound, "It is not there."
	}
	return agentproto.OutFailed, "Windows refused the change: " + err.Error()
}

// matches says whether a value's state is what the person saw.
func matches(exp *agentproto.RegExpect, found bool, typ uint32, data []byte, lastWrite string) bool {
	if exp == nil {
		return true
	}
	if exp.LastWrite != "" && exp.LastWrite != lastWrite {
		return false
	}
	if exp.Absent {
		return !found
	}
	if exp.SHA256 == "" && exp.Type == 0 {
		return true
	}
	return found && typ == exp.Type && (exp.SHA256 == "" || exp.SHA256 == agentproto.DataSHA256(data))
}

func afterOf(name string, found bool, typ uint32, data []byte) *agentproto.RegAfter {
	a := &agentproto.RegAfter{Existed: found}
	if !found {
		return a
	}
	a.Type, a.Size = typ, len(data)
	if registryrules.IsMasked(name, typ) {
		a.Masked = true
		return a
	}
	a.Data = base64.StdEncoding.EncodeToString(data)
	a.SHA256 = agentproto.DataSHA256(data)
	return a
}

func (e *engine) valueBackup(i int, it agentproto.RegItem, found bool, typ uint32, data []byte, kernel string) agentproto.RegBackup {
	b := agentproto.RegBackup{I: i, Action: it.Action, Path: nonNil(it.Path), Name: it.Name, Existed: found, Kernel: agentproto.SafeText(kernel)}
	if found {
		b.Type, b.Size = typ, len(data)
		b.Data = base64.StdEncoding.EncodeToString(data)
		if registryrules.IsMasked(*it.Name, typ) {
			b.Masked = true
		}
	}
	return b
}

func (e *engine) setValue(i int, it agentproto.RegItem, k Key) error {
	name := *it.Name
	data, err := it.ItemData()
	if err != nil {
		return e.outcome(i, false, agentproto.OutFailed, "The data is not valid.", nil, k.Kernel())
	}
	typ, old, found, err := valueBytes(k, name)
	if err != nil {
		code, msg := writeFail(err)
		return e.outcome(i, false, code, msg, nil, k.Kernel())
	}
	if found && !agentproto.EditableType(typ) {
		return e.outcome(i, false, agentproto.OutRefused, "The value's type is not one the editor changes.", nil, k.Kernel())
	}
	info, err := k.Info()
	if err != nil {
		code, msg := writeFail(err)
		return e.outcome(i, false, code, msg, nil, k.Kernel())
	}
	if !matches(it.Expect, found, typ, old, stamp(info.LastWrite)) {
		return e.outcome(i, false, agentproto.OutChangedSince, "It changed since you looked: read it again.", afterOf(name, found, typ, old), k.Kernel())
	}
	if err := e.backup(e.valueBackup(i, it, found, typ, old, k.Kernel())); err != nil {
		return err
	}
	wk, err := k.Reopen(AccessSetValue)
	if err != nil {
		code, msg := writeFail(err)
		return e.outcome(i, false, code, msg, afterOf(name, found, typ, old), k.Kernel())
	}
	defer wk.Close()
	if err := wk.SetValue(name, it.Type, data); err != nil {
		code, msg := writeFail(err)
		return e.outcome(i, false, code, msg, afterOf(name, found, typ, old), k.Kernel())
	}
	nt, nd, nf, err := valueBytes(k, name)
	if err != nil || !nf || nt != it.Type || !bytes.Equal(nd, data) {
		return e.outcome(i, false, agentproto.OutFailed, "The value was written but reading it back did not match.", afterOf(name, nf, nt, nd), k.Kernel())
	}
	return e.outcome(i, true, agentproto.OutChanged, "", afterOf(name, true, nt, nd), k.Kernel())
}

func (e *engine) deleteValue(i int, it agentproto.RegItem, k Key) error {
	name := *it.Name
	typ, old, found, err := valueBytes(k, name)
	if err != nil {
		code, msg := writeFail(err)
		return e.outcome(i, false, code, msg, nil, k.Kernel())
	}
	if !found {
		if it.Ensure {
			return e.outcome(i, true, agentproto.OutUnchanged, "", afterOf(name, false, 0, nil), k.Kernel())
		}
		return e.outcome(i, false, agentproto.OutNotFound, "The value is not there.", afterOf(name, false, 0, nil), k.Kernel())
	}
	info, err := k.Info()
	if err != nil {
		code, msg := writeFail(err)
		return e.outcome(i, false, code, msg, nil, k.Kernel())
	}
	if !matches(it.Expect, found, typ, old, stamp(info.LastWrite)) {
		return e.outcome(i, false, agentproto.OutChangedSince, "It changed since you looked: read it again.", afterOf(name, found, typ, old), k.Kernel())
	}
	if err := e.backup(e.valueBackup(i, it, found, typ, old, k.Kernel())); err != nil {
		return err
	}
	wk, err := k.Reopen(AccessSetValue)
	if err != nil {
		code, msg := writeFail(err)
		return e.outcome(i, false, code, msg, afterOf(name, true, typ, old), k.Kernel())
	}
	defer wk.Close()
	if err := wk.DeleteValue(name); err != nil {
		code, msg := writeFail(err)
		return e.outcome(i, false, code, msg, afterOf(name, true, typ, old), k.Kernel())
	}
	if _, _, still, _ := valueBytes(k, name); still {
		return e.outcome(i, false, agentproto.OutFailed, "The value was deleted but is still there.", nil, k.Kernel())
	}
	return e.outcome(i, true, agentproto.OutChanged, "", afterOf(name, false, 0, nil), k.Kernel())
}

// childName is the last name of an item's path, the key it creates or deletes.
func childName(it agentproto.RegItem) string { return it.Path[len(it.Path)-1] }

func (e *engine) createKey(i int, it agentproto.RegItem, parent Key) error {
	name := childName(it)
	if c, err := parent.OpenChild(name); err == nil {
		c.Close()
		if it.Ensure {
			return e.outcome(i, true, agentproto.OutUnchanged, "", &agentproto.RegAfter{Existed: true}, parent.Kernel()+`\`+name)
		}
		return e.outcome(i, false, agentproto.OutExists, "The key is already there.", &agentproto.RegAfter{Existed: true}, parent.Kernel()+`\`+name)
	}
	if err := e.backup(agentproto.RegBackup{I: i, Action: it.Action, Path: nonNil(it.Path), Existed: false, Kernel: agentproto.SafeText(parent.Kernel())}); err != nil {
		return err
	}
	wp, err := parent.Reopen(AccessCreate)
	if err != nil {
		code, msg := writeFail(err)
		return e.outcome(i, false, code, msg, nil, parent.Kernel())
	}
	defer wp.Close()
	c, err := wp.CreateChild(name)
	if err != nil {
		code, msg := writeFail(err)
		return e.outcome(i, false, code, msg, nil, parent.Kernel())
	}
	kernel := c.Kernel()
	c.Close()
	// The key that was made is checked like any other: a name that lands on a
	// refused or protected key is not left in place without the right to it.
	if h, names, perr := registryrules.ParseText(kernel); perr == nil {
		if r := registryrules.CheckWith(h, e.view, names, e.extra); r != nil {
			_ = parent.DeleteChild(name)
			return e.outcome(i, false, agentproto.OutRefused, "Refused by EasyRMM: "+r.Rule+". The key was removed again.", nil, kernel)
		}
	}
	return e.outcome(i, true, agentproto.OutChanged, "", &agentproto.RegAfter{Existed: true}, kernel)
}

func (e *engine) deleteKey(i int, it agentproto.RegItem, parent Key) error {
	name := childName(it)
	target, err := parent.OpenChild(name)
	if err != nil {
		if it.Ensure && errors.Is(err, ErrNotFound) {
			return e.outcome(i, true, agentproto.OutUnchanged, "", &agentproto.RegAfter{}, parent.Kernel())
		}
		code, msg := writeFail(err)
		return e.outcome(i, false, code, msg, nil, parent.Kernel())
	}
	defer target.Close()
	kernel := target.Kernel()
	if _, isLink := target.LinkTarget(); isLink {
		return e.outcome(i, false, agentproto.OutRefused, "The key is a link, which the editor does not delete.", nil, kernel)
	}
	if f := e.kernelRefusal(target); f != nil {
		return e.outcome(i, false, agentproto.OutRefused, f.msg, nil, kernel)
	}
	if why := e.protectedReason(it.Path, target, true); why != "" && !e.in.ProtectedConfirmed && !e.rolling {
		return e.outcome(i, false, agentproto.OutProtected, "This key is protected ("+why+"): it needs step-up and the device's name typed.", nil, kernel)
	}
	info, err := target.Info()
	if err != nil {
		code, msg := writeFail(err)
		return e.outcome(i, false, code, msg, nil, kernel)
	}
	if it.Action == agentproto.ActRemoveCreate && (info.Subkeys > 0 || info.Values > 0) {
		return e.outcome(i, false, agentproto.OutChangedSince, "The key is no longer empty, so it was not removed.", nil, kernel)
	}
	if it.Expect != nil && it.Expect.LastWrite != "" && it.Expect.LastWrite != stamp(info.LastWrite) {
		return e.outcome(i, false, agentproto.OutChangedSince, "It changed since you looked: read it again.", nil, kernel)
	}
	var w treeWalk
	e.walkTree(target, nil, &w)
	if w.problem != "" {
		code := agentproto.OutFailed
		if strings.HasPrefix(w.problem, "too large") {
			code = agentproto.OutTooLarge
		}
		return e.outcome(i, false, code, "The key was not deleted: it is "+w.problem+".", nil, kernel)
	}
	if err := e.backup(agentproto.RegBackup{I: i, Action: it.Action, Path: nonNil(it.Path), Existed: true, Tree: w.keys, Kernel: agentproto.SafeText(kernel)}); err != nil {
		return err
	}
	if err := e.deleteTree(target); err != nil {
		code, msg := writeFail(err)
		return e.outcome(i, false, code, msg+" Part of the key may be deleted: undo restores it from the backup.", nil, kernel)
	}
	if err := parent.DeleteChild(name); err != nil {
		code, msg := writeFail(err)
		return e.outcome(i, false, code, msg+" Part of the key may be deleted: undo restores it from the backup.", nil, kernel)
	}
	if c, err := parent.OpenChild(name); err == nil {
		c.Close()
		return e.outcome(i, false, agentproto.OutFailed, "The key was deleted but is still there.", &agentproto.RegAfter{Existed: true}, kernel)
	}
	return e.outcome(i, true, agentproto.OutChanged, "", &agentproto.RegAfter{Existed: false}, kernel)
}

// restoreKey puts a deleted key back with its subtree, and its permissions
// last, deepest key first.
func (e *engine) restoreKey(i int, it agentproto.RegItem, parent Key) error {
	name := childName(it)
	if c, err := parent.OpenChild(name); err == nil {
		c.Close()
		return e.outcome(i, false, agentproto.OutExists, "The key is already there, so it was not restored over.", &agentproto.RegAfter{Existed: true}, parent.Kernel()+`\`+name)
	}
	if err := e.backup(agentproto.RegBackup{I: i, Action: it.Action, Path: nonNil(it.Path), Existed: false, Kernel: agentproto.SafeText(parent.Kernel())}); err != nil {
		return err
	}
	wp, err := parent.Reopen(AccessCreate)
	if err != nil {
		code, msg := writeFail(err)
		return e.outcome(i, false, code, msg, nil, parent.Kernel())
	}
	defer wp.Close()
	root, err := wp.CreateChild(name)
	if err != nil {
		code, msg := writeFail(err)
		return e.outcome(i, false, code, msg, nil, parent.Kernel())
	}
	kernel := root.Kernel()
	root.Close()
	// Keys, shallow first, so every parent is there before its child.
	tree := slices.Clone(it.Tree)
	slices.SortStableFunc(tree, func(a, b agentproto.RegTreeKey) int { return len(a.Path) - len(b.Path) })
	open := func(rel []string) (Key, error) {
		cur, err := wp.OpenChild(name)
		if err != nil {
			return nil, err
		}
		for _, n := range rel {
			next, err := cur.OpenChild(n)
			cur.Close()
			if err != nil {
				return nil, err
			}
			cur = next
		}
		return cur, nil
	}
	for _, tk := range tree {
		if len(tk.Path) > 0 {
			pk, err := open(tk.Path[:len(tk.Path)-1])
			if err != nil {
				code, msg := writeFail(err)
				return e.outcome(i, false, code, msg, nil, kernel)
			}
			cp, err := pk.Reopen(AccessCreate)
			pk.Close()
			if err != nil {
				code, msg := writeFail(err)
				return e.outcome(i, false, code, msg, nil, kernel)
			}
			c, err := cp.CreateChild(tk.Path[len(tk.Path)-1])
			cp.Close()
			if err != nil {
				code, msg := writeFail(err)
				return e.outcome(i, false, code, msg, nil, kernel)
			}
			c.Close()
		}
		kk, err := open(tk.Path)
		if err != nil {
			code, msg := writeFail(err)
			return e.outcome(i, false, code, msg, nil, kernel)
		}
		vk, err := kk.Reopen(AccessSetValue)
		kk.Close()
		if err != nil {
			code, msg := writeFail(err)
			return e.outcome(i, false, code, msg, nil, kernel)
		}
		for _, v := range tk.Values {
			if v.Masked {
				continue // never kept, so never put back
			}
			data, _ := base64.StdEncoding.DecodeString(v.Data)
			if err := vk.SetValue(v.Name, v.Type, data); err != nil {
				vk.Close()
				code, msg := writeFail(err)
				return e.outcome(i, false, code, msg, nil, kernel)
			}
		}
		vk.Close()
	}
	warn := ""
	for j := len(tree) - 1; j >= 0; j-- {
		if tree[j].Sddl == "" {
			continue
		}
		kk, err := open(tree[j].Path)
		if err != nil {
			warn = " Permissions could not be put back on every key."
			continue
		}
		sk, err := kk.Reopen(AccessSecurity)
		kk.Close()
		if err == nil {
			err = sk.SetSDDL(tree[j].Sddl)
			sk.Close()
		}
		if err != nil {
			warn = " Permissions could not be put back on every key."
		}
	}
	return e.outcome(i, true, agentproto.OutRestored, strings.TrimSpace(warn), &agentproto.RegAfter{Existed: true}, kernel)
}
