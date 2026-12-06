package logconfig

import (
	"context"
	"encoding/csv"
	"fmt"
	"regexp"
	"strconv"
	"strings"

	"github.com/paulmataruso/easyrmm/internal/winpolicy"
)

// Subcategory is one row of the audit table (ADR-0060): the settings of
// Microsoft's security baselines for Windows 11 and Windows Server 2025.
type Subcategory struct {
	Name string
	GUID string
	// Success and Failure are what the table sets; a value is only raised.
	Success, Failure bool
	// DC marks a row that applies to domain controllers only, and only when
	// they are chosen.
	DC bool
}

// Every GUID below was checked on 2026-12-03 against [MS-GPAC] section 2.2.1.2,
// "Subcategory and SubcategoryGUID" (learn.microsoft.com/en-us/openspecs/
// windows_protocols/ms-gpac/77878370-0712-47cd-997d-b07053429f6d): all 30 match.
// AuditTable is the one table of audit subcategories. ADR-0054's audit check
// compares against it.
var AuditTable = []Subcategory{
	{"Credential Validation", "{0CCE923F-69AE-11D9-BED3-505054503030}", true, true, false},
	{"Kerberos Authentication Service", "{0CCE9242-69AE-11D9-BED3-505054503030}", true, true, true},
	{"Kerberos Service Ticket Operations", "{0CCE9240-69AE-11D9-BED3-505054503030}", true, true, true},
	{"Computer Account Management", "{0CCE9236-69AE-11D9-BED3-505054503030}", true, false, false},
	{"Other Account Management Events", "{0CCE923A-69AE-11D9-BED3-505054503030}", true, false, false},
	{"Security Group Management", "{0CCE9237-69AE-11D9-BED3-505054503030}", true, false, false},
	{"User Account Management", "{0CCE9235-69AE-11D9-BED3-505054503030}", true, true, false},
	{"Plug and Play Events", "{0CCE9248-69AE-11D9-BED3-505054503030}", true, false, false},
	{"Process Creation", "{0CCE922B-69AE-11D9-BED3-505054503030}", true, false, false},
	{"Directory Service Access", "{0CCE923B-69AE-11D9-BED3-505054503030}", false, true, true},
	{"Directory Service Changes", "{0CCE923C-69AE-11D9-BED3-505054503030}", true, false, true},
	{"Account Lockout", "{0CCE9217-69AE-11D9-BED3-505054503030}", false, true, false},
	{"Group Membership", "{0CCE9249-69AE-11D9-BED3-505054503030}", true, false, false},
	{"Logon", "{0CCE9215-69AE-11D9-BED3-505054503030}", true, true, false},
	{"Other Logon/Logoff Events", "{0CCE921C-69AE-11D9-BED3-505054503030}", true, true, false},
	{"Special Logon", "{0CCE921B-69AE-11D9-BED3-505054503030}", true, false, false},
	{"Detailed File Share", "{0CCE9244-69AE-11D9-BED3-505054503030}", false, true, false},
	{"File Share", "{0CCE9224-69AE-11D9-BED3-505054503030}", true, true, false},
	{"Other Object Access Events", "{0CCE9227-69AE-11D9-BED3-505054503030}", true, true, false},
	{"Removable Storage", "{0CCE9245-69AE-11D9-BED3-505054503030}", true, true, false},
	{"Audit Policy Change", "{0CCE922F-69AE-11D9-BED3-505054503030}", true, false, false},
	{"Authentication Policy Change", "{0CCE9230-69AE-11D9-BED3-505054503030}", true, false, false},
	{"Authorization Policy Change", "{0CCE9231-69AE-11D9-BED3-505054503030}", true, false, false},
	{"MPSSVC Rule-Level Policy Change", "{0CCE9232-69AE-11D9-BED3-505054503030}", true, true, false},
	{"Other Policy Change Events", "{0CCE9234-69AE-11D9-BED3-505054503030}", false, true, false},
	{"Sensitive Privilege Use", "{0CCE9228-69AE-11D9-BED3-505054503030}", true, true, false},
	{"Other System Events", "{0CCE9214-69AE-11D9-BED3-505054503030}", true, true, false},
	{"Security State Change", "{0CCE9210-69AE-11D9-BED3-505054503030}", true, false, false},
	{"Security System Extension", "{0CCE9211-69AE-11D9-BED3-505054503030}", true, false, false},
	{"System Integrity", "{0CCE9212-69AE-11D9-BED3-505054503030}", true, true, false},
}

// LogSize is a channel's least maximum size, in KB.
type LogSize struct {
	Channel string
	KB      int64
}

// LogSizes are the sizes only raised: 1,024,000 KB for Security (the STIGs'
// minimum), at least 65,536 KB for the others.
var LogSizes = []LogSize{
	{"Security", 1024000},
	{"System", 65536},
	{"Application", 65536},
	{"Microsoft-Windows-PowerShell/Operational", 65536},
	{"PowerShellCore/Operational", 65536},
}

// MinFreeForSecurityLog is the free space the system volume needs for the
// Security log to be raised.
const MinFreeForSecurityLog = 10 << 30

// RegValue is a registry value this feature sets.
type RegValue struct {
	ID, Key, Name string
	Value         int
	// Policy marks a value under a Policies key: one already there with
	// another value was set by an owner, and is left.
	Policy bool
	// Option gates the value on a setting.
	Option string
}

// Registry values set (HKLM paths).
var RegValues = []RegValue{
	{"lsa.subcategory-override", `HKLM\SYSTEM\CurrentControlSet\Control\Lsa`, "SCENoApplyLegacyAuditPolicy", 1, false, ""},
	{"audit.command-lines", `HKLM\Software\Microsoft\Windows\CurrentVersion\Policies\System\Audit`, "ProcessCreationIncludeCmdLine_Enabled", 1, true, "commandlines"},
	{"powershell.script-blocks", `HKLM\SOFTWARE\Policies\Microsoft\Windows\PowerShell\ScriptBlockLogging`, "EnableScriptBlockLogging", 1, true, ""},
	{"powershell7.script-blocks", `HKLM\SOFTWARE\Policies\Microsoft\PowerShellCore\ScriptBlockLogging`, "EnableScriptBlockLogging", 1, true, ""},
}

// Windows configures a Windows computer's logging. It runs auditpol, reg and
// wevtutil, which every Windows computer has.
type Windows struct {
	Run      Runner
	Store    *Store
	Settings Settings
	// DomainJoined and DomainController say what the computer is; nil reads
	// them from the registry.
	DomainJoined     func(context.Context) bool
	DomainController func(context.Context) bool
	// FreeSystemBytes is the system volume's free space; ok false when it
	// cannot be read.
	FreeSystemBytes func() (free uint64, ok bool)
	// LocalAuditPolicy says whether the local Group Policy object has an
	// advanced audit policy (audit.csv).
	LocalAuditPolicy func() bool
	// Owners is ADR-0054's ownership reader. With it, a value is written only
	// when the reader says no owner holds it; an owner's value is left and
	// named, and one it cannot tell is only checked. Without it (or when it
	// cannot run) a domain member's audit policy and policy values are check
	// only.
	Owners OwnerReader
	// Channels lists the logs the collector reads; nil is the default sources'.
	Channels func() []string
}

func (w *Windows) run(ctx context.Context, name string, args ...string) (string, error) {
	if w.Run == nil {
		return SystemRunner(ctx, name, args...)
	}
	return w.Run(ctx, name, args...)
}

// regGet reads a registry DWORD: its value, and whether it exists.
func (w *Windows) regGet(ctx context.Context, key, name string) (int, bool) {
	out, err := w.run(ctx, "reg", "query", key, "/v", name)
	if err != nil {
		return 0, false
	}
	for _, line := range strings.Split(out, "\n") {
		f := strings.Fields(line)
		if len(f) >= 3 && strings.EqualFold(f[0], name) {
			s := strings.TrimPrefix(strings.ToLower(f[2]), "0x")
			base := 10
			if strings.HasPrefix(strings.ToLower(f[2]), "0x") {
				base = 16
			}
			n, err := strconv.ParseInt(s, base, 32)
			return int(n), err == nil
		}
	}
	return 0, false
}

func (w *Windows) domainJoined(ctx context.Context) bool {
	if w.DomainJoined != nil {
		return w.DomainJoined(ctx)
	}
	out, err := w.run(ctx, "reg", "query", `HKLM\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters`, "/v", "Domain")
	if err != nil {
		return false
	}
	for _, line := range strings.Split(out, "\n") {
		if f := strings.Fields(line); len(f) >= 3 && strings.EqualFold(f[0], "Domain") {
			return true
		}
	}
	return false
}

func (w *Windows) domainController(ctx context.Context) bool {
	if w.DomainController != nil {
		return w.DomainController(ctx)
	}
	out, err := w.run(ctx, "reg", "query", `HKLM\SYSTEM\CurrentControlSet\Control\ProductOptions`, "/v", "ProductType")
	return err == nil && strings.Contains(out, "LanmanNT")
}

// auditState reads a subcategory's setting.
func (w *Windows) auditState(ctx context.Context, guid string) (success, failure bool, err error) {
	out, err := w.run(ctx, "auditpol", "/get", "/subcategory:"+guid, "/r")
	if err != nil {
		return false, false, fmt.Errorf("%s", errText(out, err))
	}
	rows, perr := csv.NewReader(strings.NewReader(out)).ReadAll()
	if perr != nil || len(rows) < 2 {
		return false, false, fmt.Errorf("auditpol answered in a form not understood")
	}
	row := rows[len(rows)-1]
	if len(row) < 5 {
		return false, false, fmt.Errorf("auditpol answered in a form not understood")
	}
	s := strings.ToLower(row[4])
	// The words are localized; the English ones are read, any others are
	// not a state this feature can raise.
	switch {
	case strings.Contains(s, "success") && strings.Contains(s, "failure"):
		return true, true, nil
	case strings.Contains(s, "success"):
		return true, false, nil
	case strings.Contains(s, "failure"):
		return false, true, nil
	case strings.Contains(s, "no audit"):
		return false, false, nil
	}
	return false, false, fmt.Errorf("auditpol's setting %q is not in English", row[4])
}

func flag(on bool) string {
	if on {
		return "enable"
	}
	return "disable"
}

func describe(s, f bool) string {
	switch {
	case s && f:
		return "success and failure"
	case s:
		return "success"
	case f:
		return "failure"
	}
	return "no auditing"
}

// Apply sets what the table says, only raising values, and records each
// change. Owners win: a value an owner holds is never written, and one whose
// owner cannot be told is only checked.
func (w *Windows) Apply(ctx context.Context) Report {
	var rep Report
	rec := w.Store.Load()
	dc := w.domainController(ctx)
	joined := w.domainJoined(ctx)
	owners := w.askOwners(ctx, &rep, dc)
	switch {
	case dc && !w.Settings.DomainControllers:
		rep.add("audit.policy", StatusSkipped, "this is a domain controller: its audit policy is the domain's (turn on Configure logging on domain controllers to change it)")
	case w.LocalAuditPolicy != nil && w.LocalAuditPolicy():
		rep.add("audit.policy", StatusManaged, "set by Group Policy (the local policy has an advanced audit policy)")
	default:
		w.audit(ctx, &rep, &rec, dc, joined && !dc, owners)
	}
	for _, v := range RegValues {
		if v.Option == "commandlines" && !w.Settings.CommandLines {
			if c := rec.find(v.ID); c != nil {
				w.undoReg(ctx, &rep, &rec, *c) // turned off: the value goes back as it was
				continue
			}
			rep.add(v.ID, StatusSkipped, "command lines in process events are off for this organization")
			continue
		}
		w.reg(ctx, &rep, &rec, v, owners.registry(v))
	}
	w.sizes(ctx, &rep, &rec)
	w.access(ctx, &rep, &rec, owners)
	if err := w.Store.Save(rec); err != nil {
		rep.add("record", StatusFailed, "could not save what was changed: "+err.Error())
	}
	return rep
}

func (w *Windows) audit(ctx context.Context, rep *Report, rec *Record, dc, checkOnly bool, owners ownerSet) {
	for _, sc := range AuditTable {
		id := "audit." + sc.Name
		if sc.DC && !dc {
			continue
		}
		s, f, err := w.auditState(ctx, sc.GUID)
		if err != nil {
			rep.add(id, StatusFailed, err.Error())
			continue
		}
		wantS, wantF := sc.Success && !s, sc.Failure && !f
		if !wantS && !wantF {
			rep.add(id, StatusInPlace, describe(s, f))
			continue
		}
		newS, newF := s || sc.Success, f || sc.Failure
		if a, ok := owners.audit(sc.GUID); ok {
			// The reader's answer replaces the domain-member guess.
			switch a.Result {
			case winpolicy.ResultOwner:
				rep.add(id, StatusManaged, "is "+describe(s, f)+"; held by "+a.text())
				continue
			case winpolicy.ResultCannotTell:
				rep.add(id, StatusCheck, "is "+describe(s, f)+", the table says "+describe(newS, newF)+"; "+a.text())
				continue
			}
		} else if checkOnly {
			rep.add(id, StatusCheck, "is "+describe(s, f)+", the table says "+describe(newS, newF)+"; a domain's Group Policy may own it and this computer cannot tell")
			continue
		}
		if out, err := w.run(ctx, "auditpol", "/set", "/subcategory:"+sc.GUID, "/success:"+flag(newS), "/failure:"+flag(newF)); err != nil {
			rep.add(id, StatusFailed, errText(out, err))
			continue
		}
		rec.put(Change{ID: id, Target: sc.GUID, Before: describe(s, f), Set: describe(newS, newF)})
		rep.add(id, StatusSet, "was "+describe(s, f)+", now "+describe(newS, newF))
	}
}

func (w *Windows) reg(ctx context.Context, rep *Report, rec *Record, v RegValue, owner *OwnerAnswer) {
	cur, ok := w.regGet(ctx, v.Key, v.Name)
	ours := rec.find(v.ID)
	switch {
	case ok && cur >= v.Value:
		rep.add(v.ID, StatusInPlace, "is "+strconv.Itoa(cur))
		return
	case owner != nil && owner.Result == winpolicy.ResultOwner && ours == nil:
		rep.add(v.ID, StatusManaged, "held by "+owner.text()+"; left as it is")
		return
	case owner != nil && owner.Result == winpolicy.ResultCannotTell && ours == nil:
		rep.add(v.ID, StatusCheck, "is "+valueText(cur, ok)+", the table says "+strconv.Itoa(v.Value)+"; "+owner.text())
		return
	case owner == nil && ok && v.Policy && ours == nil:
		rep.add(v.ID, StatusManaged, "set to "+strconv.Itoa(cur)+" by a policy; left as it is")
		return
	}
	if out, err := w.run(ctx, "reg", "add", v.Key, "/v", v.Name, "/t", "REG_DWORD", "/d", strconv.Itoa(v.Value), "/f"); err != nil {
		rep.add(v.ID, StatusFailed, errText(out, err))
		return
	}
	c := Change{ID: v.ID, Target: v.Key + `\` + v.Name, Set: strconv.Itoa(v.Value)}
	if ok {
		c.Before = strconv.Itoa(cur)
	} else {
		c.Absent = true
	}
	rec.put(c)
	rep.add(v.ID, StatusSet, "set to "+strconv.Itoa(v.Value))
}

var maxSizeRE = regexp.MustCompile(`(?m)^\s*maxSize:\s*(\d+)`)

// policySize reads where Group Policy holds a classic log's maximum size, in
// KB; the PowerShell logs have none.
func (w *Windows) policySize(ctx context.Context, channel string) (int, bool) {
	switch channel {
	case "Security", "System", "Application":
		return w.regGet(ctx, `HKLM\SOFTWARE\Policies\Microsoft\Windows\EventLog\`+channel, "MaxSize")
	}
	return 0, false
}

func (w *Windows) sizes(ctx context.Context, rep *Report, rec *Record) {
	for _, ls := range LogSizes {
		id := "log.size." + ls.Channel
		out, err := w.run(ctx, "wevtutil", "gl", ls.Channel)
		if err != nil {
			// The channel does not exist here (PowerShell 7 is not installed).
			rep.add(id, StatusSkipped, "there is no such log on this computer")
			continue
		}
		m := maxSizeRE.FindStringSubmatch(out)
		if m == nil {
			rep.add(id, StatusFailed, "the log's size could not be read")
			continue
		}
		bytes, _ := strconv.ParseInt(m[1], 10, 64)
		if bytes >= ls.KB*1024 {
			rep.add(id, StatusInPlace, strconv.FormatInt(bytes/1024, 10)+" KB")
			if retention(out) == StatusCheck {
				rep.add(id+".retention", StatusCheck, "the log does not overwrite as needed: it stops logging or fills the disk when full; left as it is")
			}
			continue
		}
		if _, owned := w.policySize(ctx, ls.Channel); owned && rec.find(id) == nil {
			rep.add(id, StatusManaged, "its size is set by Group Policy; left as it is")
			continue
		}
		if ls.Channel == "Security" {
			if free, ok := w.freeBytes(); ok && free < MinFreeForSecurityLog {
				rep.add(id, StatusCheck, "the system volume has under 10 GiB free: the Security log is not raised")
				continue
			}
		}
		if o, err := w.run(ctx, "wevtutil", "sl", ls.Channel, "/ms:"+strconv.FormatInt(ls.KB*1024, 10)); err != nil {
			rep.add(id, StatusFailed, errText(o, err))
			continue
		}
		rec.put(Change{ID: id, Target: ls.Channel, Before: strconv.FormatInt(bytes, 10), Set: strconv.FormatInt(ls.KB*1024, 10)})
		rep.add(id, StatusSet, "raised from "+strconv.FormatInt(bytes/1024, 10)+" KB to "+strconv.FormatInt(ls.KB, 10)+" KB")
	}
}

// retention reports a log whose retention mode is not "overwrite as needed";
// it is never changed.
func retention(out string) string {
	if regexp.MustCompile(`(?m)^\s*retention:\s*true`).MatchString(out) {
		return StatusCheck
	}
	return StatusInPlace
}

func (w *Windows) freeBytes() (uint64, bool) {
	if w.FreeSystemBytes != nil {
		return w.FreeSystemBytes()
	}
	return systemFreeBytes()
}

// Undo puts back every recorded value that still has what this feature set;
// anything changed since is left and reported.
func (w *Windows) Undo(ctx context.Context) Report {
	var rep Report
	rec := w.Store.Load()
	for _, c := range append([]Change(nil), rec.Changes...) {
		switch {
		case strings.HasPrefix(c.ID, "audit."):
			w.undoAudit(ctx, &rep, &rec, c)
		case strings.HasPrefix(c.ID, "log.access."):
			w.undoAccess(ctx, &rep, &rec, c)
		case strings.HasPrefix(c.ID, collectAccessPrefix):
			// The collector's own: UndoCollector puts these back.
		case strings.HasPrefix(c.ID, "log.size."):
			w.undoSize(ctx, &rep, &rec, c)
		default:
			w.undoReg(ctx, &rep, &rec, c)
		}
	}
	if err := w.Store.Save(rec); err != nil {
		rep.add("record", StatusFailed, err.Error())
	}
	return rep
}

func parseDescribe(s string) (success, failure bool) {
	return strings.Contains(s, "success"), strings.Contains(s, "failure")
}

func (w *Windows) undoAudit(ctx context.Context, rep *Report, rec *Record, c Change) {
	s, f, err := w.auditState(ctx, c.Target)
	if err != nil {
		rep.add(c.ID, StatusFailed, err.Error())
		return
	}
	if describe(s, f) != c.Set {
		rec.drop(c.ID)
		rep.add(c.ID, StatusLeft, "changed since: left as it is")
		return
	}
	bs, bf := parseDescribe(c.Before)
	if out, err := w.run(ctx, "auditpol", "/set", "/subcategory:"+c.Target, "/success:"+flag(bs), "/failure:"+flag(bf)); err != nil {
		rep.add(c.ID, StatusFailed, errText(out, err))
		return
	}
	rec.drop(c.ID)
	rep.add(c.ID, StatusRemoved, "back to "+c.Before)
}

func (w *Windows) undoSize(ctx context.Context, rep *Report, rec *Record, c Change) {
	out, err := w.run(ctx, "wevtutil", "gl", c.Target)
	m := maxSizeRE.FindStringSubmatch(out)
	if err != nil || m == nil {
		rec.drop(c.ID)
		rep.add(c.ID, StatusLeft, "the log is gone or unreadable")
		return
	}
	if m[1] != c.Set {
		rec.drop(c.ID)
		rep.add(c.ID, StatusLeft, "its size was changed since: left as it is")
		return
	}
	if o, err := w.run(ctx, "wevtutil", "sl", c.Target, "/ms:"+c.Before); err != nil {
		rep.add(c.ID, StatusFailed, errText(o, err))
		return
	}
	rec.drop(c.ID)
	rep.add(c.ID, StatusRemoved, "size back to "+c.Before+" bytes")
}

func (w *Windows) undoReg(ctx context.Context, rep *Report, rec *Record, c Change) {
	i := strings.LastIndex(c.Target, `\`)
	if i < 0 {
		rec.drop(c.ID)
		return
	}
	key, name := c.Target[:i], c.Target[i+1:]
	cur, ok := w.regGet(ctx, key, name)
	if !ok || strconv.Itoa(cur) != c.Set {
		rec.drop(c.ID)
		rep.add(c.ID, StatusLeft, "changed since: left as it is")
		return
	}
	var out string
	var err error
	if c.Absent {
		out, err = w.run(ctx, "reg", "delete", key, "/v", name, "/f")
	} else {
		out, err = w.run(ctx, "reg", "add", key, "/v", name, "/t", "REG_DWORD", "/d", c.Before, "/f")
	}
	if err != nil {
		rep.add(c.ID, StatusFailed, errText(out, err))
		return
	}
	rec.drop(c.ID)
	rep.add(c.ID, StatusRemoved, "put back")
}

func valueText(cur int, ok bool) string {
	if !ok {
		return "not set"
	}
	return strconv.Itoa(cur)
}

// ownerSet holds the reader's answers for this run; the zero value has none.
type ownerSet struct {
	reg map[string]OwnerAnswer
	aud map[string]OwnerAnswer
}

func (o ownerSet) registry(v RegValue) *OwnerAnswer {
	if a, ok := o.reg[v.ID]; ok {
		return &a
	}
	return nil
}

func (o ownerSet) audit(guid string) (OwnerAnswer, bool) {
	a, ok := o.aud[guidAsked(guid)]
	return a, ok
}

// askOwners asks the reader once for every value this run may write. When it
// cannot answer, the run goes on without it and says why.
func (w *Windows) askOwners(ctx context.Context, rep *Report, dc bool) ownerSet {
	if w.Owners == nil {
		return ownerSet{}
	}
	var req OwnerRequest
	var ids []string
	for _, sc := range AuditTable {
		if sc.DC && !dc {
			continue
		}
		req.Audit = append(req.Audit, guidAsked(sc.GUID))
	}
	for _, v := range RegValues {
		req.Registry = append(req.Registry, OwnerRegistry{Path: v.Key, Name: v.Name})
		ids = append(ids, v.ID)
	}
	for _, ch := range w.channels() {
		req.Registry = append(req.Registry, OwnerRegistry{Path: channelPolicyKey(ch), Name: "ChannelAccess"})
		ids = append(ids, "log.access."+ch)
	}
	ans, err := w.Owners(ctx, req)
	if err != nil {
		rep.add("owners", StatusCheck, "who owns each value could not be read ("+err.Error()+"); values a domain or policy may hold are only checked")
		return ownerSet{}
	}
	o := ownerSet{reg: map[string]OwnerAnswer{}, aud: map[string]OwnerAnswer{}}
	for i, a := range ans.Registry {
		o.reg[ids[i]] = a
	}
	for i, a := range ans.Audit {
		o.aud[req.Audit[i]] = a
	}
	return o
}
