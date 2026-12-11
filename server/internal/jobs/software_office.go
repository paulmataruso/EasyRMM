package jobs

import (
	"context"
	"errors"
	"fmt"
	"io"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/office"
	"github.com/paulmataruso/easyrmm/server/internal/officepayload"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Microsoft Office as a software manager (ADR-0105). The server owns every
// table (products, channels, the OS support matrix); the device script gets
// the resolved choices as one JSON argument and holds logic only.

// DefaultOfficeTimeout is how long an Office action may run unless the
// request says otherwise: 4 hours, the most a job may take (ADR-0105 3.3);
// a download of several gigabytes can be slow.
const DefaultOfficeTimeout = 4 * 3600

// officeScript is the device script: the install script with the lifecycle
// functions (update, repair, change channel, uninstall) put in front of the
// call that runs it. Two files keep each under the 48 KiB limit; the body the
// agent runs is one script (managers adds adminOnlyScript).
var officeScript = joinOfficeScript(officeBase, officeManage+"\n"+officeActivate)

// officeMainCall is the first line of the script's closing call.
const officeMainCall = "$officeResult = @(Invoke-OfficeMain $args)"

func joinOfficeScript(base, manage string) string {
	i := strings.LastIndex(base, officeMainCall)
	if i < 0 {
		panic("software/office.ps1 must end with the call to Invoke-OfficeMain")
	}
	return base[:i] + manage + "\n" + base[i:]
}

// OfficeFeed knows which Office builds exist per channel (office.Feed).
type OfficeFeed interface {
	Known(channel, version string) bool
}

// SetOfficeFeed gives the service the release feed. Without it no build can
// be pinned, so an install takes the newest.
func (s *Service) SetOfficeFeed(f OfficeFeed) { s.officeFeed = f }

// OfficePayloads is the server's copy of the Office files, kept for the
// "From EasyRMM" source (officepayload.Service).
type OfficePayloads interface {
	// Ready returns the files of the build for the languages, or an error that says they are
	// still being downloaded to the server (and starts that), or that the download failed.
	Ready(ctx context.Context, channel, edition, build string, langs []string) (*agentproto.OfficePayload, error)
	// Ensure starts keeping the files and returns where they stand.
	Ensure(ctx context.Context, channel, edition, build string, langs []string, force bool) (*officepayload.Payload, error)
}

// SetOfficePayloads gives the service the kept files. Without it the "From EasyRMM" source is refused.
func (s *Service) SetOfficePayloads(p OfficePayloads) { s.officePayloads = p }

// officePayload resolves the files an install from EasyRMM's own copy names, before the job is made: the
// build is the pinned one or the channel's newest.
func (s *Service) officePayload(ctx context.Context, res *office.Resolved) error {
	if res.Action != office.ActionInstall || res.Source != office.SourceEasyRMM {
		return nil
	}
	if s.officePayloads == nil {
		return apperr.Invalid("office.source", "This server cannot keep Office files; use Microsoft as the source.")
	}
	build := res.Version
	if build == "" {
		if l, ok := s.officeFeed.(interface{ Latest(channel string) string }); ok {
			build = l.Latest(res.Channel)
		}
	}
	if build == "" {
		return apperr.Invalid("office.source", "The newest Office build is not known (the release feed is off or has not been read); choose a build or use Microsoft as the source.")
	}
	p, err := s.officePayloads.Ready(ctx, res.Channel, res.Edition, build, res.Languages)
	if err != nil {
		return err
	}
	res.Payload = p
	return nil
}

// OfficePayloadFor starts keeping the files an install of the request would use, and says how far they are. It is for
// the console's deployment page; a request that does not use EasyRMM's copy answers nil.
func (s *Service) OfficePayloadFor(ctx context.Context, req office.Request, retry bool) (*officepayload.Payload, error) {
	req.AcceptEULA = true
	res, err := office.Validate(office.ActionInstall, req, office.Env{Unattended: true})
	if err != nil || res.Source != office.SourceEasyRMM || s.officePayloads == nil {
		return nil, err
	}
	build := res.Version
	if build == "" {
		if l, ok := s.officeFeed.(interface{ Latest(channel string) string }); ok {
			build = l.Latest(res.Channel)
		}
	}
	if build == "" {
		return nil, apperr.Invalid("office.source", "The newest Office build is not known (the release feed is off or has not been read).")
	}
	return s.officePayloads.Ensure(ctx, res.Channel, res.Edition, build, res.Languages, retry)
}

// OfficeODT gives an Office job the organization's uploaded Office Deployment
// Tool (WP-O6); software.Service does.
type OfficeODT interface {
	// OfficeODT opens the organization's tool: its file, size and SHA-256.
	// ok is false when the organization has none uploaded and enabled.
	OfficeODT(ctx context.Context, org uuid.UUID) (file io.ReadCloser, size int64, sha256 string, ok bool, err error)
}

// SetOfficeODT gives the service the uploaded tools. Without it no job carries one.
func (s *Service) SetOfficeODT(o OfficeODT) { s.officeODT = o }

// odtInputName is the name of the tool as an input of one device's run: the rows are
// unique by job and name, and each run is given only its own device's.
func odtInputName(device uuid.UUID) string {
	return "odt-" + strings.ReplaceAll(device.String(), "-", "")[:12] + ".exe"
}

// odtPlan says which of an Office job's computers are given the organization's
// uploaded tool. The operator's choice "uploaded" requires it of every computer, and the
// agent able to fetch inputs; otherwise a computer that has one and an agent that can
// fetch it gets it, as the fallback for when Microsoft's download fails.
func (s *Service) odtPlan(ctx context.Context, ts []target, res *office.Resolved) ([]target, error) {
	if s.officeODT == nil {
		if res.ODTSource == office.ODTUploaded {
			return nil, apperr.Invalid("office.odtSource", "Uploaded Office Deployment Tools are not available on this server.")
		}
		return nil, nil
	}
	has := map[uuid.UUID]bool{}
	var out []target
	for _, t := range ts {
		ok, seen := has[t.org]
		if !seen {
			f, _, _, found, err := s.officeODT.OfficeODT(ctx, t.org)
			if err != nil {
				return nil, err
			}
			if found {
				_ = f.Close()
			}
			ok = found
			has[t.org] = ok
		}
		canFetch := slices.Contains(t.accepts, agentproto.CapJobInputs)
		switch {
		case res.ODTSource == office.ODTUploaded && !ok:
			return nil, apperr.Invalid("office.odtSource", "No Office Deployment Tool is uploaded for the organization of "+t.name+".")
		case res.ODTSource == office.ODTUploaded && !canFetch:
			return nil, apperr.Invalid("office.odtSource", "The agent of "+t.name+" is too old to be given the uploaded tool; update it.")
		case ok && canFetch:
			out = append(out, t)
		}
	}
	return out, nil
}

// storeODT stores the tool as an input of each planned computer's run, in the
// job's own transaction, kept for as long as the job may wait. The stored hash
// must be the one the upload recorded.
func (s *Service) storeODT(ctx context.Context, tx pgx.Tx, job uuid.UUID, ts []target, keep time.Duration) error {
	for _, t := range ts {
		f, _, want, ok, err := s.officeODT.OfficeODT(ctx, t.org)
		if err != nil {
			return err
		}
		if !ok {
			return apperr.Invalid("office.odtSource", "The Office Deployment Tool of "+t.name+"'s organization was removed; reload.")
		}
		in, err := s.StoreJobInput(ctx, tx, JobInputOwner{Job: job, Organization: t.org, Site: t.site, Device: t.id, Keep: keep},
			odtInputName(t.id), f)
		_ = f.Close()
		if err != nil {
			return err
		}
		if in.SHA256 != want {
			return apperr.Conflict("odt_changed", "The uploaded Office Deployment Tool is not the file that was uploaded.")
		}
	}
	return nil
}

func (s *Service) officeKnown(channel, version string) bool {
	return s.officeFeed != nil && s.officeFeed.Known(channel, version)
}

// officeAction reports whether a is an Office action.
func officeAction(a string) bool { return office.Action(a).Valid() }

// checkOffice holds an Office request to the contract's rules (office.Validate)
// and returns its resolved form, nil when something is wrong. env.OS is nil
// here: the support matrix is applied per device when the job is made.
func (in SoftwareInput) checkOffice(f apperr.Fields, env office.Env) *office.Resolved {
	f.Check(in.Version == "", "version", "Give the Office build in the Office options, not here.")
	f.Check(officeAction(in.Action), "action", "Choose install, update, uninstall, repair or change channel.")
	if in.Office == nil {
		f.Add("office", "Choose what to install.")
		return nil
	}
	res, err := office.Validate(office.Action(in.Action), *in.Office, env)
	if err != nil {
		if e, ok := apperr.As(err); ok {
			for k, v := range e.Fields {
				f.Add(k, v)
			}
		}
		return nil
	}
	if in.Package != "" && in.Package != res.PackageName() {
		f.Add("package", "The package must be the first Office product, or empty.")
	}
	return res
}

// officeDetails are the audit details of an Office job: every choice that
// changes what is installed or removed, and that the licence terms were
// accepted. No secret exists in the request (D7).
func officeDetails(sw Software, res *office.Resolved) map[string]any {
	d := map[string]any{
		"action": sw.Action, "manager": sw.Manager, "package": res.PackageName(), "version": res.Version,
		"products": res.ODTProducts, "channel": res.Channel, "edition": res.Edition, "languages": res.Languages,
		"excludeApps": res.ExcludeApps, "eea": res.EEA, "removeOld": string(res.RemoveOld), "closeApps": res.CloseApps,
		"shared": res.Shared, "activation": res.Activation.Mode, "acceptEula": res.AcceptEULA, "odtSource": res.ODTSource,
	}
	if res.Activation.Mode == office.ModeKMS {
		d["kmsHost"], d["kmsPort"] = res.Activation.KMSHost, res.Activation.KMSPort
	}
	if res.Activation.SavedFrom != "" {
		d["savedFrom"] = res.Activation.SavedFrom
	}
	return d
}

// createOffice is CreateSoftwareJob for Office. Each device must pass the OS
// support matrix before the job is made, and a saved entry the request names
// must belong to the device's organization.
func (s *Service) createOffice(ctx context.Context, c access.Caller, in SoftwareInput, res *office.Resolved, ids []uuid.UUID, wait, timeout int) (*Job, error) {
	if err := s.officePayload(ctx, res); err != nil {
		return nil, err
	}
	arg, err := res.ScriptArg(timeout)
	if err != nil {
		return nil, err
	}
	sw := in.Software
	sw.Package = res.PackageName()
	sp := &spec{
		kind: KindSoftware, software: &sw, name: res.Label(), shell: agentproto.ShellPowerShell, body: managers[ManagerOffice].script,
		args: []string{arg}, timeout: timeout, auditAction: "device.software_action", heldWindowEnd: in.HeldWindowEnd,
		details: officeDetails(sw, res),
	}
	if res.Payload != nil {
		sp.alsoRequires = append(sp.alsoRequires, agentproto.CapOfficePayload)
		sp.details["source"], sp.details["payloadBuild"] = office.SourceEasyRMM, res.Payload.Build
	}
	r := rule{perm: rbac.PermSoftwareManage, verb: "manage software", platforms: []string{"windows"}, runsOn: "Microsoft Office runs on"}
	return s.create(ctx, c, wait, sp, func(ctx context.Context, tx pgx.Tx) ([]target, error) {
		ts, err := s.targets(ctx, tx, c, ids, r)
		if err != nil {
			return nil, err
		}
		if err := s.officeSupported(ctx, tx, ts, in, res); err != nil {
			return nil, err
		}
		if err := officeSavedFrom(ctx, tx, ts, res); err != nil {
			return nil, err
		}
		given, err := s.odtPlan(ctx, ts, res)
		if err != nil {
			return nil, err
		}
		if len(given) > 0 {
			// The tool travels as an input of each run (WP-O6): the signed size counts its slot, and the job
			// keeps the input for as long as it may wait for an offline computer.
			sp.inputs = []agentproto.JobInput{{Name: odtInputName(uuid.Max), SHA256: strings.Repeat("f", 64), Size: 1 << 62}}
			if res.ODTSource == office.ODTUploaded {
				sp.alsoRequires = append(sp.alsoRequires, agentproto.CapJobInputs)
			}
			sp.inserted = func(ctx context.Context, tx pgx.Tx, job uuid.UUID, expires time.Time) error {
				return s.storeODT(ctx, tx, job, given, time.Until(expires)+time.Hour)
			}
			sp.details["odtUploaded"] = len(given)
		}
		return ts, nil
	})
}

// OfficeDeviceVerdict is the support matrix's answer for one computer, for the
// console's review page: what a job would refuse, before any job is made.
type OfficeDeviceVerdict struct {
	DeviceID uuid.UUID `json:"deviceId"`
	Name     string    `json:"name"`
	Allowed  bool      `json:"allowed"`
	// Reason is one sentence when the computer is refused.
	Reason string `json:"reason,omitempty"`
	// Note is a warning on an allowed computer.
	Note string `json:"note,omitempty"`
}

// CheckOfficeDevices answers, per computer, whether the Office request would
// be accepted. It makes no job and changes nothing: the same targets rule and
// support matrix as CreateSoftwareJob, one verdict per device.
func (s *Service) CheckOfficeDevices(ctx context.Context, c access.Caller, in SoftwareInput) ([]OfficeDeviceVerdict, error) {
	f := apperr.Fields{}
	ids := checkDevices(f, in.DeviceIDs)
	in.Manager = ManagerOffice
	_, res := in.checkWith(f, office.Env{KnownBuild: s.officeKnown})
	if err := f.Err(); err != nil {
		return nil, err
	}
	r := rule{perm: rbac.PermSoftwareManage, verb: "manage software", platforms: []string{"windows"}, runsOn: "Microsoft Office runs on"}
	var out []OfficeDeviceVerdict
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		ts, err := s.targets(ctx, tx, c, ids, r)
		if err != nil {
			return err
		}
		out, err = s.officeVerdicts(ctx, tx, ts, in, res)
		return err
	})
	return out, err
}

// officeSupported applies the OS support matrix to every device: an
// unsupported or unknown Windows build is refused before any job exists.
// Actions that name no product (update, repair, uninstall of what is
// installed) skip it.
func (s *Service) officeSupported(ctx context.Context, tx pgx.Tx, ts []target, in SoftwareInput, res *office.Resolved) error {
	vs, err := s.officeVerdicts(ctx, tx, ts, in, res)
	if err != nil {
		return err
	}
	var refused []string
	for _, v := range vs {
		if !v.Allowed {
			refused = append(refused, v.Name+": "+v.Reason)
		}
	}
	switch len(refused) {
	case 0:
		return nil
	case 1:
		return apperr.Invalid("office.os", refused[0])
	}
	return apperr.Invalid("office.os", fmt.Sprintf("%s (and %d more devices cannot take it either)", refused[0], len(refused)-1))
}

// officeVerdicts is the support matrix for every target, in order.
func (s *Service) officeVerdicts(ctx context.Context, tx pgx.Tx, ts []target, in SoftwareInput, res *office.Resolved) ([]OfficeDeviceVerdict, error) {
	out := make([]OfficeDeviceVerdict, 0, len(ts))
	if res == nil || res.Family == "" {
		for _, t := range ts {
			out = append(out, OfficeDeviceVerdict{DeviceID: t.id, Name: t.name, Allowed: true})
		}
		return out, nil
	}
	ids := make([]uuid.UUID, len(ts))
	for i, t := range ts {
		ids[i] = t.id
	}
	rows, err := tx.Query(ctx, `SELECT d.id, COALESCE(i.data->'os'->>'name', ''), COALESCE(i.data->'os'->>'kernel', ''), COALESCE(d.agent_arch, '')
		FROM devices d LEFT JOIN device_inventory i ON i.device_id = d.id WHERE d.id = ANY ($1)`, ids)
	if err != nil {
		return nil, err
	}
	type facts struct{ name, kernel, arch string }
	byID := map[uuid.UUID]facts{}
	for rows.Next() {
		var id uuid.UUID
		var fc facts
		if err := rows.Scan(&id, &fc.name, &fc.kernel, &fc.arch); err != nil {
			rows.Close()
			return nil, err
		}
		byID[id] = fc
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}
	for _, t := range ts {
		v := OfficeDeviceVerdict{DeviceID: t.id, Name: t.name}
		fc := byID[t.id]
		if fc.name == "" || fc.kernel == "" {
			v.Reason = "It has not reported its Windows version yet; try again after its next inventory."
			out = append(out, v)
			continue
		}
		os := office.ParseOS(fc.name, windowsBuild(fc.kernel), goArchToOS(fc.arch))
		if _, err := office.Validate(office.Action(in.Action), *in.Office, office.Env{OS: &os, KnownBuild: s.officeKnown}); err != nil {
			v.Reason = "Office cannot be installed."
			if e, _ := apperr.As(err); e != nil {
				if m := e.Fields["office.os"]; m != "" {
					v.Reason = m
				} else {
					for _, m := range e.Fields {
						v.Reason = m
						break
					}
				}
			}
		} else {
			v.Allowed = true
			v.Note = office.Check(res.Family, os, res.Edition).Note
		}
		out = append(out, v)
	}
	return out, nil
}

// windowsBuild is the build number of an inventory kernel string such as
// "22631.4460"; 0 when it is not one.
func windowsBuild(kernel string) int {
	head, _, _ := strings.Cut(kernel, ".")
	n, err := strconv.Atoi(head)
	if err != nil || n < 0 {
		return 0
	}
	return n
}

// goArchToOS maps the agent's GOARCH to the support matrix's names.
func goArchToOS(a string) string {
	switch a {
	case "arm64":
		return "arm64"
	case "386":
		return "x86"
	}
	return "x64"
}

// officeSavedFrom refuses a saved entry that is not an Office entry of every
// target device's organization, as createPrivate does for packages. The entry is
// a saved Office package (software_catalog) or an Office deployment, whose
// Install now and install-on-check-in jobs name the deployment's id.
func officeSavedFrom(ctx context.Context, tx pgx.Tx, ts []target, res *office.Resolved) error {
	saved := res.Activation.SavedFrom
	if saved == "" {
		return nil
	}
	id, err := uuid.Parse(saved)
	if err != nil {
		return apperr.Invalid("office.activation.savedFrom", "Choose a saved Office package.")
	}
	var org uuid.UUID
	err = tx.QueryRow(ctx, `SELECT organization_id FROM software_catalog WHERE id = $1 AND source = 'office'
		UNION ALL SELECT organization_id FROM office_deployments WHERE id = $1`, id).Scan(&org)
	if errors.Is(err, pgx.ErrNoRows) {
		return apperr.Invalid("office.activation.savedFrom", "That saved Office package does not exist.")
	} else if err != nil {
		return err
	}
	for _, t := range ts {
		if t.org != org {
			return apperr.Invalid("office.activation.savedFrom", "That saved Office package belongs to another organization.")
		}
	}
	return nil
}
