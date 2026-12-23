package software

import (
	"context"
	"slices"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Putting a private package on devices and seeing where it went (ADR-0119).

// DeployInput asks for a package on some devices: the ones listed, or all of a
// site or a device group. Exactly one of the three is given.
type DeployInput struct {
	Action    string      `json:"action"`
	DeviceIDs []uuid.UUID `json:"deviceIds,omitempty"`
	SiteID    *uuid.UUID  `json:"siteId,omitempty"`
	GroupID   *uuid.UUID  `json:"groupId,omitempty"`
	// TimeoutSeconds and WaitHours are as for any software job.
	TimeoutSeconds int `json:"timeoutSeconds,omitempty"`
	WaitHours      int `json:"waitHours,omitempty"`
}

// Why a device was left out of a deployment.
const (
	SkipPlatform   = "unsupported_platform"
	SkipNoAgent    = "no_agent"
	SkipOldAgent   = "agent_too_old"
	SkipPermission = "no_permission"
)

// SkippedDevice is a device a deployment left out, and why.
type SkippedDevice struct {
	DeviceID uuid.UUID `json:"deviceId"`
	Name     string    `json:"name"`
	Reason   string    `json:"reason"`
}

// DeployResult is what a deployment started.
type DeployResult struct {
	Jobs    []uuid.UUID     `json:"jobs"`
	Devices int             `json:"devices"`
	Skipped []SkippedDevice `json:"skipped"`
}

func (e *Entry) needsNewAgent() bool {
	return e.InstallArgs != "" || e.UninstallRun != "" || e.DetectKind != ""
}

func (e *Entry) jobSoftware(action string) jobs.Software {
	return jobs.Software{Action: action, Manager: jobs.ManagerPrivate, Package: e.Identifier,
		PackageID: e.ID.String(), SHA256: e.SHA256, InstallerType: e.InstallerType, Size: e.FileSize}
}

// privateEntry is a private package the caller may manage.
func (s *Service) privateEntry(ctx context.Context, c access.Caller, id uuid.UUID) (*Entry, error) {
	e, err := s.GetEntry(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if e.Source != SourcePrivate || e.OfficeODT {
		return nil, apperr.NotFound()
	}
	return e, nil
}

// Deploy creates the software jobs that install, update or remove a private
// package on the chosen devices, as the caller. Devices that cannot take it
// are left out and named; the jobs service checks the rest again and audits
// each one.
func (s *Service) Deploy(ctx context.Context, c access.Caller, id uuid.UUID, in DeployInput) (*DeployResult, error) {
	e, err := s.privateEntry(ctx, c, id)
	if err != nil {
		return nil, err
	}
	f := apperr.Fields{}
	f.Check(slices.Contains([]string{jobs.ActionInstall, jobs.ActionUpgrade, jobs.ActionUninstall}, in.Action), "action", "Choose install, update or uninstall.")
	chosen := 0
	for _, ok := range []bool{len(in.DeviceIDs) > 0, in.SiteID != nil, in.GroupID != nil} {
		if ok {
			chosen++
		}
	}
	f.Check(chosen == 1, "deviceIds", "Choose devices, a site or a device group.")
	f.Check(len(in.DeviceIDs) <= 5*jobs.MaxDevices, "deviceIds", "Choose fewer devices at once.")
	if err := f.Err(); err != nil {
		return nil, err
	}
	if !e.Enabled {
		return nil, apperr.Conflict("package_disabled", "Turn the package on before deploying it.")
	}
	if in.Action == jobs.ActionUninstall && e.InstallerType == agentproto.PackageEXE && e.UninstallRun == "" {
		return nil, apperr.Invalid("action", "This .exe package has no uninstall command, so EasyRMM cannot remove it. Add one to the package.")
	}
	res := &DeployResult{Jobs: []uuid.UUID{}, Skipped: []SkippedDevice{}}
	var take []uuid.UUID
	platform := jobs.PrivatePlatform(e.InstallerType)
	// What a Linux inventory calls the package format.
	format := map[string]string{agentproto.PackageDEB: "dpkg", agentproto.PackageRPM: "rpm"}[e.InstallerType]
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT d.id, d.name, d.platform, d.site_id, d.agent_public_key IS NOT NULL AND NOT d.quick_assist,
				coalesce(`+jobs.AcceptsNowSQL+`, '{}'), coalesce(i.package_manager, '')
			FROM devices d LEFT JOIN device_inventory i ON i.device_id = d.id
			WHERE d.organization_id = $1 AND ($2::uuid[] IS NULL OR d.id = ANY ($2)) AND ($3::uuid IS NULL OR d.site_id = $3)
				AND ($4::uuid IS NULL OR d.device_group_id = $4)
			ORDER BY lower(d.name), d.id`, e.OrganizationID, in.DeviceIDs, in.SiteID, in.GroupID)
		if err != nil {
			return err
		}
		defer rows.Close()
		found := 0
		for rows.Next() {
			var d SkippedDevice
			var os, pm string
			var site uuid.UUID
			var agent bool
			var accepts []string
			if err := rows.Scan(&d.DeviceID, &d.Name, &os, &site, &agent, &accepts, &pm); err != nil {
				return err
			}
			found++
			switch {
			case !c.Can(rbac.PermDeviceView, rbac.Site(e.OrganizationID, site)):
				found--
				continue
			case !c.Can(rbac.PermSoftwareManage, rbac.Site(e.OrganizationID, site)):
				d.Reason = SkipPermission
			case os != platform || (format != "" && pm != "" && pm != format):
				d.Reason = SkipPlatform
			case !agent:
				d.Reason = SkipNoAgent
			case !slices.Contains(accepts, agentproto.CapJobNative) || !slices.Contains(accepts, agentproto.CapJobParams) ||
				(e.needsNewAgent() && !slices.Contains(accepts, agentproto.CapPrivateInstallV2)):
				d.Reason = SkipOldAgent
			default:
				take = append(take, d.DeviceID)
				continue
			}
			res.Skipped = append(res.Skipped, d)
		}
		if err := rows.Err(); err != nil {
			return err
		}
		if len(in.DeviceIDs) > 0 && found < len(in.DeviceIDs) {
			return apperr.Invalid("deviceIds", "A chosen device does not exist, or does not belong to the package's organization.")
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	for part := range slices.Chunk(take, jobs.MaxDevices) {
		job, err := s.jobs.CreateSoftwareJob(ctx, c, jobs.SoftwareInput{DeviceIDs: part, Software: e.jobSoftware(in.Action),
			TimeoutSeconds: in.TimeoutSeconds, WaitHours: in.WaitHours})
		if err != nil {
			return nil, err
		}
		res.Jobs = append(res.Jobs, job.ID)
		res.Devices += len(part)
	}
	return res, nil
}

// Where a package stands on a device, from its latest job there.
const (
	DeployInstalled = "installed"
	DeployRemoved   = "removed"
	DeployFailed    = "failed"
	DeployPending   = "pending"
	// DeployUnavailable is a device that is offline: its job is still
	// waiting, or expired waiting.
	DeployUnavailable = "unavailable"
	DeployCanceled    = "canceled"
)

// Deployment of a package to one device.
type PackageDeployment struct {
	DeviceID   uuid.UUID  `json:"deviceId"`
	DeviceName string     `json:"deviceName"`
	SiteName   string     `json:"siteName"`
	Status     string     `json:"status"`
	Action     string     `json:"action"`
	ExitCode   *int       `json:"exitCode"`
	Error      string     `json:"error,omitempty"`
	JobID      uuid.UUID  `json:"jobId"`
	StartedAt  time.Time  `json:"createdAt"`
	FinishedAt *time.Time `json:"finishedAt"`
}

func deployStatus(run, action string, online bool) string {
	switch run {
	case "succeeded":
		if action == jobs.ActionUninstall {
			return DeployRemoved
		}
		return DeployInstalled
	case "queued":
		if !online {
			return DeployUnavailable
		}
		return DeployPending
	case "sent", "running":
		return DeployPending
	case "expired":
		return DeployUnavailable
	case "canceled":
		return DeployCanceled
	}
	return DeployFailed
}

// Deployments lists, per device, the latest job of a private package, for the
// devices the caller manages software on. The job's output keeps its own
// permission and is read on the job's page.
func (s *Service) Deployments(ctx context.Context, c access.Caller, id uuid.UUID) ([]PackageDeployment, error) {
	e, err := s.privateEntry(ctx, c, id)
	if err != nil {
		return nil, err
	}
	out := []PackageDeployment{}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT DISTINCT ON (lower(d.name), r.device_id) r.device_id, d.name, s.name, d.site_id, r.status,
				coalesce(j.params ->> 'action', ''), r.exit_code, r.error, r.job_id, r.created_at, r.finished_at,
				coalesce(d.agent_last_seen_at > now() - make_interval(secs => d.agent_heartbeat_seconds * 3), false)
			FROM job_runs r JOIN jobs j ON j.id = r.job_id JOIN devices d ON d.id = r.device_id JOIN sites s ON s.id = d.site_id
			WHERE d.organization_id = $1 AND j.body = $2 AND j.params ->> 'packageId' = $3
			ORDER BY lower(d.name), r.device_id, r.created_at DESC, r.id LIMIT $4`,
			e.OrganizationID, agentproto.NativePrivateInstall, e.ID.String(), MaxListed)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var p PackageDeployment
			var site uuid.UUID
			var run string
			var online bool
			if err := rows.Scan(&p.DeviceID, &p.DeviceName, &p.SiteName, &site, &run, &p.Action, &p.ExitCode, &p.Error, &p.JobID,
				&p.StartedAt, &p.FinishedAt, &online); err != nil {
				return err
			}
			if !c.Can(rbac.PermSoftwareManage, rbac.Site(e.OrganizationID, site)) {
				continue
			}
			p.Status = deployStatus(run, p.Action, online)
			out = append(out, p)
		}
		return rows.Err()
	})
	return out, err
}
