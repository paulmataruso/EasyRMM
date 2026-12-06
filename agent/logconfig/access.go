package logconfig

import (
	"context"
	"crypto/sha1" //nolint:gosec // Windows derives a service's SID with SHA-1; this is not a security use
	"encoding/binary"
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"unicode/utf16"

	"github.com/paulmataruso/easyrmm/agent/logcollect"
	"github.com/paulmataruso/easyrmm/internal/winpolicy"
)

// CollectorService is the Windows collector's service; its virtual account
// is NT SERVICE\easyrmm-collect (ADR-0060, "The collector").
const CollectorService = "easyrmm-collect"

// serviceSID is the SID Windows derives from a service's name: S-1-5-80 and
// the five 32-bit words of the SHA-1 of the upper-cased name in UTF-16LE.
// It is the same on every computer.
func serviceSID(name string) string {
	u := utf16.Encode([]rune(strings.ToUpper(name)))
	b := make([]byte, 2*len(u))
	for i, c := range u {
		binary.LittleEndian.PutUint16(b[2*i:], c)
	}
	sum := sha1.Sum(b) //nolint:gosec // see the import
	var sb strings.Builder
	sb.WriteString("S-1-5-80")
	for i := 0; i < 5; i++ {
		sb.WriteString("-" + strconv.FormatUint(uint64(binary.LittleEndian.Uint32(sum[4*i:])), 10))
	}
	return sb.String()
}

// CollectorSID is the collector's SID, which the channels' access lists name.
func CollectorSID() string { return serviceSID(CollectorService) }

// readRight is the right to read a channel (EVT_READ).
const readRight = 0x1

var (
	aceRE   = regexp.MustCompile(`\(([^()]*)\)`)
	aliases = map[string]string{"SY": "S-1-5-18", "BA": "S-1-5-32-544", "ER": "S-1-5-32-573"}
)

// sidOf is a trustee in SDDL, as a SID string where it is a known alias.
func sidOf(t string) string {
	t = strings.ToUpper(strings.TrimSpace(t))
	if s, ok := aliases[t]; ok {
		return s
	}
	return t
}

// ace is one access control entry of an SDDL string.
type ace struct {
	kind, flags string
	rights      uint32
	rest        string // object and inherit GUIDs, as written
	trustee     string
}

func parseACE(s string) (ace, bool) {
	f := strings.Split(s, ";")
	if len(f) != 6 || f[0] != "A" && f[0] != "D" {
		return ace{}, false
	}
	r := strings.ToLower(f[2])
	if !strings.HasPrefix(r, "0x") {
		return ace{}, false // symbolic rights are not edited
	}
	n, err := strconv.ParseUint(r[2:], 16, 32)
	if err != nil {
		return ace{}, false
	}
	return ace{kind: f[0], flags: f[1], rights: uint32(n), rest: f[3] + ";" + f[4], trustee: f[5]}, true
}

func (a ace) String() string {
	p := strings.SplitN(a.rest, ";", 2)
	return fmt.Sprintf("(%s;%s;0x%x;%s;%s;%s)", a.kind, a.flags, a.rights, p[0], p[1], a.trustee)
}

// split gives an SDDL string's head (owner, group, "D:" and its flags), its
// entries, and the tail (a system access list, "S:...").
func split(sddl string) (head string, aces []string, tail string, ok bool) {
	d := strings.Index(sddl, "D:")
	if d < 0 {
		return "", nil, "", false
	}
	i := strings.IndexByte(sddl[d:], '(')
	if i < 0 {
		return "", nil, "", false
	}
	head = sddl[:d+i]
	rest := sddl[d+i:]
	end := 0
	for _, m := range aceRE.FindAllStringSubmatchIndex(rest, -1) {
		if m[0] != end {
			break
		}
		aces = append(aces, rest[m[2]:m[3]])
		end = m[1]
	}
	return head, aces, rest[end:], true
}

// grantsRead reports whether sid has an allow entry with the read right.
func grantsRead(sddl, sid string) bool {
	_, aces, _, ok := split(sddl)
	if !ok {
		return false
	}
	for _, s := range aces {
		if a, ok := parseACE(s); ok && a.kind == "A" && sidOf(a.trustee) == sid && a.rights&readRight != 0 {
			return true
		}
	}
	return false
}

// withRead adds read for sid at the end of the list when it has none. ok is
// false for a list that cannot be read.
func withRead(sddl, sid string) (string, bool) {
	head, aces, tail, ok := split(sddl)
	if !ok {
		return sddl, false
	}
	for _, s := range aces {
		if _, ok := parseACE(s); !ok {
			return sddl, false
		}
	}
	if grantsRead(sddl, sid) {
		return sddl, true
	}
	return head + strings.Join(parenthesise(aces), "") + "(A;;0x1;;;" + sid + ")" + tail, true
}

func parenthesise(aces []string) []string {
	out := make([]string, len(aces))
	for i, a := range aces {
		out[i] = "(" + a + ")"
	}
	return out
}

// onlyReaders removes the read right from every allow entry whose trustee is
// not in keep; write rights stay as they are, and an entry left with no rights
// goes. ok is false for a list that cannot be read.
func onlyReaders(sddl string, keep ...string) (string, bool) {
	head, aces, tail, ok := split(sddl)
	if !ok {
		return sddl, false
	}
	var out []string
	for _, s := range aces {
		a, ok := parseACE(s)
		if !ok {
			return sddl, false
		}
		if a.kind == "A" && a.rights&readRight != 0 && !contains(keep, sidOf(a.trustee)) {
			a.rights &^= readRight
			if a.rights == 0 {
				continue
			}
			s = a.String()
			s = s[1 : len(s)-1]
		}
		out = append(out, s)
	}
	return head + strings.Join(parenthesise(out), "") + tail, true
}

func contains(l []string, s string) bool {
	for _, x := range l {
		if x == s {
			return true
		}
	}
	return false
}

var accessRE = regexp.MustCompile(`(?m)^\s*channelAccess:\s*(\S+)`)

// channelAccess is a channel's access list as Windows reports it; ok is false
// when the channel does not exist here.
func (w *Windows) channelAccess(ctx context.Context, channel string) (string, bool) {
	out, err := w.run(ctx, "wevtutil", "gl", channel)
	if err != nil {
		return "", false
	}
	m := accessRE.FindStringSubmatch(out)
	if m == nil {
		return "", false
	}
	return m[1], true
}

// regGetString reads a registry string value.
func (w *Windows) regGetString(ctx context.Context, key, name string) (string, bool) {
	out, err := w.run(ctx, "reg", "query", key, "/v", name)
	if err != nil {
		return "", false
	}
	for _, line := range strings.Split(out, "\n") {
		f := strings.Fields(line)
		if len(f) >= 3 && strings.EqualFold(f[0], name) && strings.HasPrefix(f[1], "REG_") {
			return strings.Join(f[2:], " "), true
		}
	}
	return "", false
}

// powerShellLogs are the logs whose readers are narrowed (ADR-0060, Who can
// read the PowerShell logs): script blocks hold whatever secrets scripts do.
var powerShellLogs = map[string]bool{
	"Microsoft-Windows-PowerShell/Operational": true,
	"PowerShellCore/Operational":               true,
}

// classicPowerShell is the classic Windows PowerShell log, whose list is its
// CustomSD value.
const (
	classicPowerShell = "Windows PowerShell"
	classicKey        = `HKLM\SYSTEM\CurrentControlSet\Services\EventLog\Windows PowerShell`
)

// channelPolicyKey is where Group Policy's "Configure log access" keeps a
// channel's list.
func channelPolicyKey(channel string) string {
	return `HKLM\SOFTWARE\Policies\Microsoft\Windows\EventLog\` + channel
}

// channels are the logs the collector reads.
func (w *Windows) channels() []string {
	if w.Channels != nil {
		return w.Channels()
	}
	var out []string
	seen := map[string]bool{}
	for _, c := range logcollect.DefaultChannels {
		if !seen[c.Name] {
			seen[c.Name] = true
			out = append(out, c.Name)
		}
	}
	return out
}

// access gives the collector read access to each channel it collects, without
// any group, and narrows who reads the PowerShell logs. Where Group Policy (or
// an owner the reader cannot tell) holds a channel's list, it is not changed:
// the channel is collected only if the list already grants the collector.
func (w *Windows) access(ctx context.Context, rep *Report, rec *Record, owners ownerSet) {
	sid := CollectorSID()
	keep := []string{"S-1-5-18", "S-1-5-32-544", "S-1-5-32-573", sid}
	for _, ch := range w.channels() {
		w.grantChannel(ctx, rep, rec, owners, "log.access.", ch, powerShellLogs[ch], keep)
	}
	w.classicAccess(ctx, rep, rec, keep)
}

// collectAccessPrefix names the changes GrantCollector records: the grants of
// a computer where Configure logging is off, which only turning collection
// off (or the uninstall) puts back.
const collectAccessPrefix = "collect.access."

// GrantCollector gives the collector read access to each channel it collects,
// as Configure logging does, for a computer where Configure logging is off
// (ADR-0060, the Windows collector): the list before is recorded for
// UndoCollector. A list Group Policy holds is never changed. It narrows no
// one's access: that is Configure logging's.
func (w *Windows) GrantCollector(ctx context.Context) Report {
	var rep Report
	rec := w.Store.Load()
	for _, ch := range w.channels() {
		w.grantChannel(ctx, &rep, &rec, ownerSet{}, collectAccessPrefix, ch, false, nil)
	}
	if err := w.Store.Save(rec); err != nil {
		rep.add("record", StatusFailed, "could not save what was changed: "+err.Error())
	}
	return rep
}

// UndoCollector puts back the access lists GrantCollector changed, where they
// still have what it set.
func (w *Windows) UndoCollector(ctx context.Context) Report {
	var rep Report
	rec := w.Store.Load()
	for _, c := range append([]Change(nil), rec.Changes...) {
		if strings.HasPrefix(c.ID, collectAccessPrefix) {
			w.undoAccess(ctx, &rep, &rec, c)
		}
	}
	if err := w.Store.Save(rec); err != nil {
		rep.add("record", StatusFailed, err.Error())
	}
	return rep
}

// grantChannel adds the collector's read right to one channel's list under
// the change id prefix+ch; narrow also removes the other readers' (the
// PowerShell logs, with keep the readers that stay).
func (w *Windows) grantChannel(ctx context.Context, rep *Report, rec *Record, owners ownerSet, prefix, ch string, narrow bool, keep []string) {
	sid := CollectorSID()
	id := prefix + ch
	cur, ok := w.channelAccess(ctx, ch)
	if !ok {
		rep.add(id, StatusSkipped, "there is no such log on this computer")
		return
	}
	want, ok := withRead(cur, sid)
	if ok && narrow {
		want, ok = onlyReaders(want, keep...)
	}
	if !ok {
		rep.add(id, StatusCheck, "the log's access list is in a form not understood; left as it is")
		return
	}
	if want == cur {
		rep.add(id, StatusInPlace, "the collector can read it")
		return
	}
	if owned, why := w.accessOwner(ctx, ch, rec.find(id) != nil, owners); owned != "" {
		status := StatusManaged
		if owned == "check" {
			status = StatusCheck
		}
		if grantsRead(cur, sid) {
			rep.add(id, StatusInPlace, "the collector can read it; its access list is held elsewhere ("+why+")")
		} else {
			rep.add(id, status, "not collected: its access list is held elsewhere ("+why+"); add "+sid+" (NT SERVICE\\"+CollectorService+") to Group Policy's Configure log access for this log")
		}
		return
	}
	if out, err := w.run(ctx, "wevtutil", "sl", ch, "/ca:"+want); err != nil {
		rep.add(id, StatusFailed, errText(out, err))
		return
	}
	rec.put(Change{ID: id, Target: ch, Before: cur, Set: want})
	rep.add(id, StatusSet, "the collector can read it"+narrowed(narrow))
}

func narrowed(ps bool) string {
	if ps {
		return "; other readers' read right removed"
	}
	return ""
}

// accessOwner says whether another owner holds the channel's access list:
// "owner" or "check" (cannot tell), with why; "" when none holds it. Once this
// feature has changed the list, the list is its own.
func (w *Windows) accessOwner(ctx context.Context, ch string, ours bool, owners ownerSet) (string, string) {
	if ours {
		return "", ""
	}
	if a, ok := owners.reg["log.access."+ch]; ok {
		switch a.Result {
		case winpolicy.ResultOwner:
			return "owner", a.text()
		case winpolicy.ResultCannotTell:
			return "check", a.text()
		}
		return "", ""
	}
	if _, held := w.regGetString(ctx, channelPolicyKey(ch), "ChannelAccess"); held {
		return "owner", "Group Policy's Configure log access"
	}
	return "", ""
}

// classicAccess narrows the classic Windows PowerShell log's readers: its
// CustomSD value, where there is one to change.
func (w *Windows) classicAccess(ctx context.Context, rep *Report, rec *Record, keep []string) {
	id := "log.access." + classicPowerShell
	cur, ok := w.channelAccess(ctx, classicPowerShell)
	if !ok {
		rep.add(id, StatusSkipped, "there is no such log on this computer")
		return
	}
	want, ok := onlyReaders(cur, keep...)
	if !ok {
		rep.add(id, StatusCheck, "the log's access list is in a form not understood; left as it is")
		return
	}
	if want == cur {
		rep.add(id, StatusInPlace, "only administrators, Event Log Readers and the collector read it")
		return
	}
	before, had := w.regGetString(ctx, classicKey, "CustomSD")
	if out, err := w.run(ctx, "reg", "add", classicKey, "/v", "CustomSD", "/t", "REG_SZ", "/d", want, "/f"); err != nil {
		rep.add(id, StatusFailed, errText(out, err))
		return
	}
	rec.put(Change{ID: id, Target: classicKey + `\CustomSD`, Before: before, Absent: !had, Set: want})
	rep.add(id, StatusSet, "other readers' read right removed")
}

func (w *Windows) undoAccess(ctx context.Context, rep *Report, rec *Record, c Change) {
	if strings.HasSuffix(c.Target, `\CustomSD`) {
		key := strings.TrimSuffix(c.Target, `\CustomSD`)
		cur, ok := w.regGetString(ctx, key, "CustomSD")
		if !ok || cur != c.Set {
			rec.drop(c.ID)
			rep.add(c.ID, StatusLeft, "changed since: left as it is")
			return
		}
		var out string
		var err error
		if c.Absent {
			out, err = w.run(ctx, "reg", "delete", key, "/v", "CustomSD", "/f")
		} else {
			out, err = w.run(ctx, "reg", "add", key, "/v", "CustomSD", "/t", "REG_SZ", "/d", c.Before, "/f")
		}
		if err != nil {
			rep.add(c.ID, StatusFailed, errText(out, err))
			return
		}
		rec.drop(c.ID)
		rep.add(c.ID, StatusRemoved, "put back")
		return
	}
	cur, ok := w.channelAccess(ctx, c.Target)
	if !ok || cur != c.Set {
		rec.drop(c.ID)
		rep.add(c.ID, StatusLeft, "changed since, or the log is gone: left as it is")
		return
	}
	if out, err := w.run(ctx, "wevtutil", "sl", c.Target, "/ca:"+c.Before); err != nil {
		rep.add(c.ID, StatusFailed, errText(out, err))
		return
	}
	rec.drop(c.ID)
	rep.add(c.ID, StatusRemoved, "access list back as it was")
}
