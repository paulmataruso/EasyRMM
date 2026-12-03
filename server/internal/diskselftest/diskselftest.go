// Package diskselftest starts a drive's own self-test, or reads its log, on a
// Linux computer (ADR-0065, slice 7). A self-test writes a command to the
// drive, so it has a permission of its own (disk.selftest, Site
// Administrator and up), runs as a signed job of the native kind
// disk_selftest, is recorded in the audit log, and never starts on its own: a
// person asks. The test runs inside the drive; the job ends when the drive
// has accepted it, and the log is read by a second job of the same kind.
package diskselftest

import (
	"context"
	_ "embed" // the script
	"encoding/json"
	"errors"
	"regexp"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

//go:embed selftest.sh
var script string

// The actions of a disk self-test job.
const (
	ActionShort    = "short"
	ActionExtended = "extended"
	ActionLog      = "log"
)

// timeout is how long the job may run: the drive has accepted the command in
// seconds; the test itself runs on in the drive.
const timeout = 120

// AuditAction is the record each job writes.
const AuditAction = "device.disk_selftest"

// diskName is what the kernel calls a disk (sda, nvme0n1): the name the
// health report keeps for it.
var diskName = regexp.MustCompile(`^(?:(?:sd|vd|xvd)[a-z]{1,2}|hd[a-z]|nvme[0-9]{1,2}n[0-9]{1,2}|mmcblk[0-9]{1,2})$`)

// Service starts self-test jobs.
type Service struct {
	db   *database.DB
	jobs *jobs.Service
}

// New returns a Service and registers it to read the results of
// disk_selftest jobs. There is nothing to keep from one: the run's output is
// the result.
func New(db *database.DB, js *jobs.Service) *Service {
	s := &Service{db: db, jobs: js}
	js.RegisterNative(jobs.KindDiskSelfTest, func(context.Context, pgx.Tx, jobs.NativeResult) error { return nil })
	return s
}

// Start starts a self-test (ActionShort, ActionExtended) or reads the
// self-test log (ActionLog) of one of a Linux computer's disks, named by its
// health key. It needs disk.selftest at the computer's site.
func (s *Service) Start(ctx context.Context, c access.Caller, deviceID uuid.UUID, diskKey, action string) (*jobs.Job, error) {
	label := ""
	switch action {
	case ActionShort:
		label = "short self-test"
	case ActionExtended:
		label = "extended self-test"
	case ActionLog:
		label = "self-test log"
	default:
		return nil, apperr.Invalid("action", "Choose short, extended or log.")
	}
	d, err := devices.Lookup(ctx, s.db, c, deviceID)
	if err != nil {
		return nil, err
	}
	if d.Platform != "linux" {
		return nil, apperr.Invalid("deviceId", "Drive self-tests run on Linux computers; this is not one.")
	}
	if !c.Can(rbac.PermDiskSelfTest, rbac.Site(d.OrganizationID, d.SiteID)) {
		return nil, apperr.Forbidden()
	}
	name, model, err := s.disk(ctx, c, deviceID, diskKey)
	if err != nil {
		return nil, err
	}
	payload, err := json.Marshal(map[string]string{"action": action, "disk": name})
	if err != nil {
		return nil, err
	}
	return s.jobs.CreateNativeJob(ctx, c, deviceID, jobs.NativeJob{
		Kind: jobs.KindDiskSelfTest, Name: "Drive " + label + ": " + name, Shell: agentproto.ShellBash, Body: script,
		Args: []string{action, name}, Timeout: timeout, Payload: payload, Perm: rbac.PermDiskSelfTest, Verb: "run drive self-tests",
		Platform: "linux", AuditAction: AuditAction,
		Details: map[string]any{"action": action, "disk": name, "model": model, "diskKey": diskKey},
	})
}

// disk reads the kernel's name and the model of a disk the device's last
// report still lists, and refuses any other.
func (s *Service) disk(ctx context.Context, c access.Caller, device uuid.UUID, key string) (name, model string, err error) {
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT name, model FROM device_disk_health WHERE device_id = $1 AND disk_key = $2 AND missing_since IS NULL`,
			device, key).Scan(&name, &model)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return "", "", apperr.NotFound()
	}
	if err != nil {
		return "", "", err
	}
	if !diskName.MatchString(name) {
		return "", "", apperr.Invalid("disk", "This disk's name is not one a self-test can address (a Linux disk like sda or nvme0n1).")
	}
	return name, model, nil
}
