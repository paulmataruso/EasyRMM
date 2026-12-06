// Package policy is the Windows half of the one-click inbound firewall wizard (ADR-0101, plan section 3.6, package FW3W).
//
// The host part is PowerShell (src/, built by ../gen.sh with hostrun's keep-or-revert): a preview that changes nothing, an apply that arms
// the way back first and allows before it blocks, an undo, keep, revert-now and status. This package is what the server does with them: it
// builds the rules from the wizard's specification (the library entries on the computer's real ports, the management networks, ping),
// implements fwpolicy.Backend, registers the change module with package changes, and settles every result.
//
// The scripts are native jobs of the kind jobs.KindWindowsFirewall, not catalogue actions: a change's keep and revert jobs are built by
// package changes, and the apply and undo are what the wizard's API (package fwpolicy) starts after its own checks (a fresh preview,
// the typed computer name, the step-up). The one catalogue action is the read of the computer's own ports.
package policy

import (
	"context"
	"embed"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/agentreach"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/fwcatalog"
	"github.com/paulmataruso/easyrmm/server/internal/fwpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/firewall"
)

//go:embed scripts/*.ps1
var scripts embed.FS

// Runner is the runner file the wizard's scripts arm on the computer (hostrun's keep-or-revert with the firewall's restore functions).
// The scripts carry it inside; this copy is what the tests and the CI proofs run.
//
//go:embed runner/firewall-revert.txt
var Runner string

func script(name string) string {
	b, err := scripts.ReadFile("scripts/" + name + ".ps1")
	if err != nil {
		panic("firewall policy: no script " + name)
	}
	return string(b)
}

// The change modules (device_changes.module): the policy, and the undo of a kept policy (which a person keeps like any change).
const (
	ModulePolicy     = fwpolicy.Module
	ModulePolicyUndo = "firewall_policy_undo"
)

// The actions of a policy job.
const (
	ActionPreview = "policy_preview"
	ActionApply   = "policy_apply"
	ActionUndo    = "policy_undo"
	ActionStatus  = "policy_status"
	ActionKeep    = "change_keep"
	ActionRevert  = "change_revert"
)

// PortsAction is the catalogue action that reads the computer's own remote access ports.
const PortsAction = "windows_firewall.policy_ports"

// Names the scripts and the server agree on.
const (
	// RulePrefix starts the name of every rule the wizard adds: EasyRMM-P-<first 8 characters of the operation>-<NN>.
	RulePrefix = "EasyRMM-P-"
	// RuleGroup is the group of the rules the wizard adds.
	RuleGroup = "EasyRMM policy"
	// maxRules bounds the rules one policy adds (the two characters of the rule's number).
	maxRules = 99
)

// Timeouts of the jobs, in seconds.
const (
	readTimeout   = 120
	changeTimeout = 300
	keepTimeout   = 90
)

// PortsResult is policy_ports' result.
type PortsResult struct {
	RDP   []string `json:"rdp"`
	WinRM []string `json:"winrm"`
	SSH   []string `json:"ssh"`
}

// Actions is the policy's catalogue: the read of the computer's own ports, which the wizard needs before it can name Remote Desktop's
// port. Add it to the module catalogue next to firewall.Actions().
func Actions() []winmod.Action {
	a := winmod.Action{
		Module: modules.WindowsFirewall,
		Name:   PortsAction, Label: "Read the remote access ports", Version: 1,
		Script: script("policy_ports"), ScriptSHA256: pins["policy_ports"],
		Permission: rbac.PermDeviceView, Timeout: 60,
		Keep: time.Hour, Decode: winmod.Typed[PortsResult](),
	}
	a.Freshness = time.Hour
	return []winmod.Action{a}
}

// WriteActions are the firewall writes the device-change gate refuses while a change is open (revert_pending).
var WriteActions = []string{
	"windows_firewall.rule_create", "windows_firewall.rule_update", "windows_firewall.rule_delete", "windows_firewall.rule_enable", "windows_firewall.profile_set",
}

// Service is the Windows firewall policy module.
type Service struct {
	db      *database.DB
	jobs    *jobs.Service
	changes *changes.Service
	policy  *fwpolicy.Service
	now     func() time.Time
}

// New builds the module and registers who reads the results of its jobs. Call Register next.
func New(db *database.DB, js *jobs.Service) *Service {
	s := &Service{db: db, jobs: js, now: time.Now}
	js.RegisterNative(jobs.KindWindowsFirewall, s.record)
	return s
}

// Register joins the wizard: the firewall's writes are gated while a change is open, the two change modules are kept, reverted and read
// through package changes, and this module serves Windows computers for the wizard. Call it while the server starts.
func (s *Service) Register(c *changes.Service, p *fwpolicy.Service) {
	s.changes, s.policy = c, p
	c.RegisterWrites(jobs.KindWinmod, WriteActions...)
	c.RegisterWrites(jobs.KindWindowsFirewall, ActionApply, ActionUndo)
	for _, name := range []string{ModulePolicy, ModulePolicyUndo} {
		c.RegisterModule(changes.Module{
			Name: name, Perm: rbac.PermDeviceHarden,
			Keep: func(ch changes.Change) jobs.NativeJob {
				return s.changeJob(ch, ActionKeep, "Firewall policy: keep the change", keepTimeout)
			},
			Revert: func(ch changes.Change) jobs.NativeJob {
				return s.changeJob(ch, ActionRevert, "Firewall policy: put the change back", readTimeout)
			},
			Status: func(ch changes.Change) jobs.NativeJob {
				return s.changeJob(ch, ActionStatus, "Firewall policy: read the change", keepTimeout)
			},
		})
	}
	p.RegisterBackend(fwcatalog.Windows, backend{s})
}

// payload is what a policy job keeps for its result's reader.
type payload struct {
	Action  string          `json:"action"`
	OpID    uuid.UUID       `json:"opId"`
	SpecSha string          `json:"specSha,omitempty"`
	Spec    json.RawMessage `json:"spec,omitempty"`
	// Undoes is the policy change an undo takes away (set on the undo's own jobs).
	Undoes uuid.UUID `json:"undoes,omitempty"`
}

// ruleDef is one allow rule the server asks the computer to add.
type ruleDef struct {
	Name        string   `json:"name"`
	DisplayName string   `json:"displayName"`
	Text        string   `json:"text"`
	Protocol    string   `json:"protocol"`
	LocalPort   string   `json:"localPort"`
	ICMPType    string   `json:"icmpType"`
	Remote      []string `json:"remote"`
}

type keepRef struct {
	Ref     string `json:"ref"`
	Disable bool   `json:"disable"`
}

// request is the parameter document of a preview and an apply (the script's $p).
type request struct {
	OpID            string    `json:"opId"`
	SpecSha         string    `json:"specSha"`
	WindowSeconds   int       `json:"windowSeconds"`
	Profiles        []string  `json:"profiles"`
	Echo            string    `json:"echo"`
	Management      []string  `json:"management"`
	VirtualNetworks bool      `json:"virtualNetworks"`
	Prefix          string    `json:"prefix"`
	Rules           []ruleDef `json:"rules"`
	Vnet            []ruleDef `json:"vnet"`
	HostRdp         []string  `json:"hostRdp"`
	Keep            []keepRef `json:"keep"`
	Acknowledged    []string  `json:"acknowledged"`
}

// RulePrefixFor is the start of the names of the rules of one operation.
func RulePrefixFor(op uuid.UUID) string { return RulePrefix + op.String()[:8] + "-" }

// BuildRequest turns the wizard's specification, resolved on the computer's real ports, into the document the scripts take: the rules
// with their names, ports and addresses. The computer judges them; nothing about a rule is decided there.
func BuildRequest(r fwpolicy.Request) (json.RawMessage, error) {
	prefix := RulePrefixFor(r.Spec.OpID)
	req := request{
		OpID: r.Spec.OpID.String(), SpecSha: r.SpecSha, WindowSeconds: r.Spec.RevertMinutes * 60,
		Profiles: nonNil(r.Spec.Profiles), Echo: r.Spec.ICMPEcho, Management: nonNil(r.Spec.Management),
		VirtualNetworks: r.Spec.VirtualNetworks, Prefix: prefix, Vnet: []ruleDef{}, HostRdp: []string{},
		Keep: []keepRef{}, Acknowledged: nonNil(r.Spec.Acknowledged),
	}
	for _, k := range r.Spec.Keep {
		req.Keep = append(req.Keep, keepRef{Ref: k.Ref, Disable: k.Disable})
	}
	rules, err := buildRules(r, prefix)
	if err != nil {
		return nil, err
	}
	req.Rules = rules
	req.Vnet = []ruleDef{
		{Name: prefix + "V1", DisplayName: "EasyRMM policy: DHCP and DNS from virtual networks (UDP)", Text: "Allow DHCP and DNS (UDP 53, 67) from the virtual networks on this computer", Protocol: "UDP", LocalPort: "53,67", Remote: []string{}},
		{Name: prefix + "V2", DisplayName: "EasyRMM policy: DNS from virtual networks (TCP)", Text: "Allow DNS (TCP 53) from the virtual networks on this computer", Protocol: "TCP", LocalPort: "53", Remote: []string{}},
	}
	for _, rs := range r.Resolved {
		if rs.ID != "rdp" {
			continue
		}
		for _, rule := range rs.Rules {
			if rule.Protocol == fwcatalog.TCP && !slices.Contains(req.HostRdp, rule.Port) {
				req.HostRdp = append(req.HostRdp, rule.Port)
			}
		}
	}
	sort.Strings(req.HostRdp)
	return json.Marshal(req)
}

func nonNil(s []string) []string {
	if s == nil {
		return []string{}
	}
	return s
}

// scopeRemote is a rule's RemoteAddress list for a scope: Any is empty, LocalSubnet is the computer's own networks.
func scopeRemote(from string, addrs, mgmt []string) []string {
	switch from {
	case fwpolicy.FromLocal:
		return []string{"LocalSubnet"}
	case fwpolicy.FromManagement:
		return slices.Clone(mgmt)
	case fwpolicy.FromCustom:
		return slices.Clone(addrs)
	}
	return []string{}
}

func scopeText(from string, remote []string) string {
	switch from {
	case fwpolicy.FromLocal:
		return "the local networks"
	case fwpolicy.FromManagement:
		return "the management networks (" + strings.Join(remote, ", ") + ")"
	case fwpolicy.FromCustom:
		return strings.Join(remote, ", ")
	}
	return "anywhere"
}

// icmpTypes are the ICMP numbers of the library's type names, per protocol.
var icmpTypes = map[string]map[string]string{
	fwcatalog.ICMP:   {fwcatalog.EchoRequest: "8"},
	fwcatalog.ICMPv6: {fwcatalog.EchoRequest: "128"},
}

// buildRules makes the rules, in a fixed order: the management networks first (all traffic), then the services, the extra ports and ping.
func buildRules(r fwpolicy.Request, prefix string) ([]ruleDef, error) {
	sp := r.Spec
	var out []ruleDef
	add := func(d ruleDef) error {
		for _, o := range out {
			if o.Protocol == d.Protocol && o.LocalPort == d.LocalPort && o.ICMPType == d.ICMPType && slices.Equal(o.Remote, d.Remote) {
				return nil
			}
		}
		if len(out) >= maxRules {
			return apperr.Invalid("services", "The policy needs more than 99 rules. Choose fewer services.")
		}
		d.Name = fmt.Sprintf("%s%02d", prefix, len(out)+1)
		out = append(out, d)
		return nil
	}
	if len(sp.Management) > 0 {
		if err := add(ruleDef{DisplayName: "EasyRMM policy: management networks", Text: "Allow everything from the management networks (" + strings.Join(sp.Management, ", ") + ")",
			Protocol: "Any", Remote: slices.Clone(sp.Management)}); err != nil {
			return nil, err
		}
	}
	// One rule per service, protocol and scope: the ports of a service that share a protocol go in one rule.
	for _, rs := range r.Resolved {
		e, _ := fwcatalog.Get(rs.ID)
		remote := scopeRemote(rs.From, rs.Addresses, sp.Management)
		type group struct {
			proto string
			ports []string
		}
		var groups []*group
		var icmps []fwcatalog.Rule
		for _, rule := range rs.Rules {
			switch rule.Protocol {
			case fwcatalog.TCP, fwcatalog.UDP:
				var g *group
				for _, x := range groups {
					if x.proto == rule.Protocol {
						g = x
					}
				}
				if g == nil {
					g = &group{proto: rule.Protocol}
					groups = append(groups, g)
				}
				if !slices.Contains(g.ports, rule.Port) {
					g.ports = append(g.ports, rule.Port)
				}
			case fwcatalog.ICMP, fwcatalog.ICMPv6:
				icmps = append(icmps, rule)
			}
		}
		for _, g := range groups {
			proto := strings.ToUpper(g.proto)
			ports := strings.Join(g.ports, ",")
			if err := add(ruleDef{DisplayName: "EasyRMM policy: " + e.Label + " (" + proto + ")",
				Text:     "Allow " + e.Label + " (" + proto + " " + ports + ") from " + scopeText(rs.From, remote),
				Protocol: proto, LocalPort: ports, Remote: remote}); err != nil {
				return nil, err
			}
		}
		for _, rule := range icmps {
			num, ok := icmpTypes[rule.Protocol][rule.ICMPType]
			if !ok {
				return nil, apperr.Invalid("services", "The library entry "+rs.ID+" has an ICMP type this firewall cannot name.")
			}
			proto := "ICMPv4"
			if rule.Protocol == fwcatalog.ICMPv6 {
				proto = "ICMPv6"
			}
			if err := add(ruleDef{DisplayName: "EasyRMM policy: " + e.Label + " (" + proto + ")",
				Text:     "Allow " + e.Label + " (" + proto + " type " + num + ") from " + scopeText(rs.From, remote),
				Protocol: proto, ICMPType: num, Remote: remote}); err != nil {
				return nil, err
			}
		}
	}
	for _, x := range sp.ExtraPorts {
		remote := scopeRemote(x.From, x.Addresses, sp.Management)
		proto := strings.ToUpper(x.Protocol)
		if err := add(ruleDef{DisplayName: "EasyRMM policy: port " + x.Port + " (" + proto + ")",
			Text:     "Allow " + proto + " " + x.Port + " from " + scopeText(x.From, remote),
			Protocol: proto, LocalPort: x.Port, Remote: remote}); err != nil {
			return nil, err
		}
	}
	if sp.ICMPEcho == fwpolicy.EchoAny || sp.ICMPEcho == fwpolicy.EchoManagement {
		from := fwpolicy.FromAny
		if sp.ICMPEcho == fwpolicy.EchoManagement {
			from = fwpolicy.FromManagement
		}
		remote := scopeRemote(from, nil, sp.Management)
		if from == fwpolicy.FromManagement && len(remote) == 0 {
			return nil, apperr.Invalid("icmpEcho", "Ping from the management networks needs a management network.")
		}
		for _, v := range []struct{ proto, num string }{{"ICMPv4", "8"}, {"ICMPv6", "128"}} {
			if err := add(ruleDef{DisplayName: "EasyRMM policy: ping (" + v.proto + ")", Text: "Answer ping (" + v.proto + " echo) from " + scopeText(from, remote),
				Protocol: v.proto, ICMPType: v.num, Remote: remote}); err != nil {
				return nil, err
			}
		}
	}
	if out == nil {
		out = []ruleDef{}
	}
	return out, nil
}

// changeJob keeps, reverts or reads one change on its computer.
func (s *Service) changeJob(ch changes.Change, action, label string, timeout int) jobs.NativeJob {
	pl := payload{Action: action, OpID: ch.ID}
	params, _ := json.Marshal(map[string]string{"opId": ch.ID.String()})
	return s.job(action, label, pl, params, timeout, rbac.PermDeviceHarden, "change the firewall")
}

func (s *Service) job(action, label string, pl payload, params json.RawMessage, timeout int, perm rbac.Permission, verb string) jobs.NativeJob {
	body, _ := json.Marshal(pl)
	details := map[string]any{"action": action}
	if pl.OpID != uuid.Nil {
		details["opId"] = pl.OpID.String()
	}
	return jobs.NativeJob{
		Kind: jobs.KindWindowsFirewall, Name: label, Shell: agentproto.ShellPowerShell, Body: script(action), Params: params,
		Timeout: timeout, Payload: body, Perm: perm, Verb: verb, Platform: "windows",
		AuditAction: "device.windows_firewall_policy", Details: details,
	}
}

// backend is the Windows module as fwpolicy sees it.
type backend struct{ s *Service }

func (backend) ReadPerm() rbac.Permission { return rbac.PermDeviceView }

// Ports reads the Remote Desktop ports the computer last reported (the snapshot of policy_ports). With none known it asks the computer and
// answers ports_unknown: the wizard never takes 3389 for granted.
func (b backend) Ports(ctx context.Context, c access.Caller, d *devices.Device) (fwpolicy.HostPorts, error) {
	var data []byte
	var taken time.Time
	err := b.s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `SELECT taken_at, data FROM windows_module_snapshots WHERE device_id = $1 AND action = $2 AND params_hash = ''`,
			d.ID, PortsAction).Scan(&taken, &data)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		return err
	})
	if err != nil {
		return fwpolicy.HostPorts{}, err
	}
	var res PortsResult
	if len(data) > 0 {
		_ = json.Unmarshal(data, &res)
	}
	if len(res.RDP) > 0 && b.s.now().Sub(taken) < 6*time.Hour {
		return fwpolicy.HostPorts{RDP: res.RDP}, nil
	}
	if _, err := b.s.jobs.RunWinmod(ctx, c, jobs.WinmodInput{DeviceID: d.ID, Action: PortsAction, Params: json.RawMessage(`{}`), Automatic: true}); err != nil {
		return fwpolicy.HostPorts{}, err
	}
	if len(res.RDP) > 0 {
		return fwpolicy.HostPorts{RDP: res.RDP}, nil
	}
	return fwpolicy.HostPorts{}, apperr.Conflict("ports_unknown", "This computer's Remote Desktop port is being read. Try again in a few seconds.")
}

func (b backend) PreviewJob(ctx context.Context, c access.Caller, r fwpolicy.Request) (*jobs.Job, error) {
	params, err := BuildRequest(r)
	if err != nil {
		return nil, err
	}
	spec, _ := json.Marshal(r.Spec)
	pl := payload{Action: ActionPreview, OpID: r.Spec.OpID, SpecSha: r.SpecSha, Spec: spec}
	return b.s.jobs.CreateNativeJob(ctx, c, r.Device.ID, b.s.job(ActionPreview, "Firewall policy: preview", pl, params, readTimeout, rbac.PermDeviceView, "check the firewall"))
}

func (b backend) ApplyJob(ctx context.Context, c access.Caller, r fwpolicy.Request) (*jobs.Job, error) {
	params, err := BuildRequest(r)
	if err != nil {
		return nil, err
	}
	pl := payload{Action: ActionApply, OpID: r.Spec.OpID, SpecSha: r.SpecSha}
	nj := b.s.job(ActionApply, "Firewall policy: apply", pl, params, changeTimeout, rbac.PermDeviceHarden, "change the firewall")
	nj.Action, nj.Change = ActionApply, r.Change
	return b.s.jobs.CreateNativeJob(ctx, c, r.Device.ID, nj)
}

func (b backend) UndoJob(ctx context.Context, c access.Caller, d *devices.Device, kept changes.Change) (*jobs.Job, error) {
	op := uuid.New()
	spec, _ := json.Marshal(struct {
		Undoes uuid.UUID `json:"undoes"`
	}{kept.ID})
	// What the kept policy did, as the computer told the server when it was kept: used only when the computer has dropped its own record.
	var hs struct {
		Saved json.RawMessage `json:"saved"`
	}
	_ = json.Unmarshal(kept.HostState, &hs)
	doc := map[string]any{"opId": op.String(), "undoes": kept.ID.String(), "windowSeconds": changes.DefaultWindow}
	if len(hs.Saved) > 0 && string(hs.Saved) != "null" {
		doc["saved"] = hs.Saved
	}
	params, _ := json.Marshal(doc)
	pl := payload{Action: ActionUndo, OpID: op, Undoes: kept.ID}
	nj := b.s.job(ActionUndo, "Firewall policy: take away", pl, params, changeTimeout, rbac.PermDeviceHarden, "change the firewall")
	nj.Action = ActionUndo
	nj.Change = &jobs.ChangeRef{OpID: op, Module: ModulePolicyUndo, WindowSeconds: changes.DefaultWindow, Spec: spec}
	return b.s.jobs.CreateNativeJob(ctx, c, d.ID, nj)
}

// hostResult is the result line of a script.
type hostResult struct {
	OK   bool            `json:"ok"`
	Data json.RawMessage `json:"data"`
	Err  *struct {
		Code    string `json:"code"`
		Message string `json:"message"`
	} `json:"error"`
}

// parse reads the last non-empty line of a script's output: the winmod prefix and {ok, version, data, error}.
func parse(stdout string) (*hostResult, error) {
	lines := strings.Split(strings.TrimRight(stdout, "\r\n \t"), "\n")
	body, ok := strings.CutPrefix(strings.TrimSpace(lines[len(lines)-1]), winmod.ResultPrefix)
	if !ok {
		return nil, errors.New("not a result line")
	}
	var r hostResult
	if err := json.Unmarshal([]byte(body), &r); err != nil {
		return nil, err
	}
	if !r.OK && r.Err == nil {
		return nil, errors.New("a refusal without a reason")
	}
	return &r, nil
}

// hostChange is the change a script reports.
type hostChange struct {
	State    string `json:"state"`
	Deadline string `json:"deadlineUtc"`
}

// record reads the result of a policy job, in the result's transaction.
func (s *Service) record(ctx context.Context, tx pgx.Tx, r jobs.NativeResult) error {
	var p payload
	if err := json.Unmarshal(r.Payload, &p); err != nil {
		return jobs.RefusedResult("is not a firewall policy job")
	}
	res, err := parse(r.Stdout)
	if err != nil {
		return jobs.RefusedResult("did not end with a result the server can read")
	}
	switch p.Action {
	case ActionPreview:
		if !res.OK {
			return jobs.RefusedResult(res.Err.Message)
		}
		if s.policy == nil || p.OpID == uuid.Nil {
			return jobs.RefusedResult("the preview is not for a known operation")
		}
		return s.policy.RecordPreview(ctx, tx, r.Device, p.OpID, p.SpecSha, p.Spec, withServer(res.Data))
	case ActionApply, ActionUndo:
		if !res.OK {
			// The computer turned the change down before it changed anything (or put it back at once): close the change with the reason.
			return s.settle(ctx, tx, p.OpID, changes.HostRefused, "", map[string]string{"code": res.Err.Code, "message": res.Err.Message})
		}
	default:
		if !res.OK {
			return jobs.RefusedResult(res.Err.Message)
		}
	}
	var d struct {
		Change json.RawMessage `json:"change"`
	}
	if err := json.Unmarshal(res.Data, &d); err != nil || len(d.Change) == 0 {
		return jobs.RefusedResult("did not report the change it was for")
	}
	var hc hostChange
	if err := json.Unmarshal(d.Change, &hc); err != nil || hc.State == "" {
		return jobs.RefusedResult("did not report the change it was for")
	}
	if err := s.settle(ctx, tx, p.OpID, hc.State, hc.Deadline, d.Change); err != nil {
		return err
	}
	if hc.State == changes.HostKept && s.changes != nil {
		// A kept undo means the policy it took away is undone. The keep job's payload does not say which policy that was, so the
		// computer names it: its record of the kept undo carries "undoes".
		var kept struct {
			Kind  string `json:"kind"`
			Saved struct {
				Undoes string `json:"undoes"`
			} `json:"saved"`
		}
		if json.Unmarshal(d.Change, &kept) == nil && kept.Kind == "undo" {
			if id, err := uuid.Parse(kept.Saved.Undoes); err == nil {
				return s.changes.MarkUndone(ctx, tx, id)
			}
		}
	}
	return nil
}

// withServer adds the addresses the EasyRMM agents connect to, for the wizard's chips (the computer cannot know them).
func withServer(preview json.RawMessage) json.RawMessage {
	var m map[string]json.RawMessage
	if json.Unmarshal(preview, &m) != nil {
		return preview
	}
	addrs := []string{}
	for _, a := range agentreach.Addresses(firewall.ServerEndpoints()) {
		addrs = append(addrs, a.String())
	}
	m["serverAddresses"], _ = json.Marshal(addrs)
	out, err := json.Marshal(m)
	if err != nil {
		return preview
	}
	return out
}

func (s *Service) settle(ctx context.Context, tx pgx.Tx, op uuid.UUID, state, deadline string, detail any) error {
	if s.changes == nil || op == uuid.Nil {
		return jobs.RefusedResult("the change is not known to this server")
	}
	rec := changes.HostRecord{State: state}
	if deadline != "" {
		if t, err := time.Parse(time.RFC3339Nano, deadline); err == nil {
			rec.Deadline = &t
		}
	}
	switch v := detail.(type) {
	case json.RawMessage:
		rec.Detail = v
	default:
		rec.Detail, _ = json.Marshal(v)
	}
	return s.changes.Settle(ctx, tx, op, rec)
}
