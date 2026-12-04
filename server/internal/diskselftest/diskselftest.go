// Package diskselftest starts a drive's own self-test, or reads its log, and
// runs Windows' volume scan and memory test (ADR-0065, slice 7). A self-test
// writes a command to the drive, so it has a permission of its own
// (disk.selftest, Site Administrator and up), runs as a signed job of the
// native kind disk_selftest, is recorded in the audit log, and never starts
// on its own: a person, or a schedule a person set, asks. The test runs
// inside the drive; the job ends when the drive has accepted it. The result
// is the drive's own log, which the agent reads with the disk's health
// reading and the server judges (ADR-0065).
//
// On Linux the job is a script that runs smartctl; on Windows it is the
// agent's native handler, which sends the commands through the storage APIs
// the disk health reading uses. The volume scan (chkdsk /scan) and the memory
// test are scripts, on Windows only.
package diskselftest

import (
	"context"
	_ "embed" // the scripts
	"encoding/json"
	"errors"
	"regexp"
	"strings"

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

//go:embed windiag.ps1
var winScript string

// The actions of a disk self-test job.
const (
	ActionShort    = "short"
	ActionExtended = "extended"
	ActionLog      = "log"
)

// The actions of a Windows diagnostic job.
const (
	// ActionChkdsk is an online, read-only scan of one volume.
	ActionChkdsk = "chkdsk"
	// ActionMemTest schedules the Windows Memory Diagnostic for the next
	// restart; ActionMemCancel takes that back; ActionMemResult prints what it
	// last wrote.
	ActionMemTest   = "memtest"
	ActionMemCancel = "memtest_cancel"
	ActionMemResult = "memtest_result"
)

// timeout is how long a self-test job may run: the drive has accepted the
// command in seconds; the test itself runs on in the drive.
const timeout = 120

// scanTimeout is how long a volume scan may run.
const scanTimeout = 4 * 3600

// AuditAction is the record each job writes.
const AuditAction = "device.disk_selftest"

// diskName is what the kernel calls a disk (sda, nvme0n1), and winDisk what
// Windows does (PhysicalDrive1): the names the health report keeps.
var (
	diskName = regexp.MustCompile(`^(?:(?:sd|vd|xvd)[a-z]{1,2}|hd[a-z]|nvme[0-9]{1,2}n[0-9]{1,2}|mmcblk[0-9]{1,2})$`)
	winDisk  = regexp.MustCompile(`^PhysicalDrive[0-9]{1,2}$`)
	// driveLetter is a Windows volume: a letter and a colon.
	driveLetter = regexp.MustCompile(`^[A-Z]:$`)
)

// Service starts self-test jobs.
type Service struct {
	db   *database.DB
	jobs *jobs.Service
}

// New returns a Service and registers it to read the results of
// disk_selftest jobs. A drive's test keeps nothing here (its log is read with
// the health reading) and a native result that says no fails the run; a
// Windows volume scan and the memory test's result are read into a hardware
// item (diag.go).
func New(db *database.DB, js *jobs.Service) *Service {
	s := &Service{db: db, jobs: js}
	js.RegisterNative(jobs.KindDiskSelfTest, func(ctx context.Context, tx pgx.Tx, r jobs.NativeResult) error {
		if msg, failed := nativeFailure(r.Stdout); failed {
			return jobs.RefusedResult("the drive could not do it: " + strings.TrimSuffix(msg, "."))
		}
		// A Windows volume scan and the memory test's result are kept as the
		// computer's state (diag.go).
		return recordDiagnostic(ctx, tx, r)
	})
	return s
}

// nativeFailure reads the last line of a native handler's output: whether it
// is a result that says no, and the reason it gives. Output without such a line
// (a Linux script's) is not a failure here.
func nativeFailure(stdout string) (string, bool) {
	lines := strings.Split(strings.TrimSpace(stdout), "\n")
	last := strings.TrimSpace(lines[len(lines)-1])
	body, ok := strings.CutPrefix(last, agentproto.NativeResultPrefix)
	if !ok {
		return "", false
	}
	var env struct {
		OK    bool `json:"ok"`
		Error struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if json.Unmarshal([]byte(body), &env) != nil || env.OK {
		return "", false
	}
	if env.Error.Message == "" {
		return "no reason was given", true
	}
	return env.Error.Message, true
}

// Start starts a self-test (ActionShort, ActionExtended) or reads the
// self-test log (ActionLog) of one of a computer's disks, named by its health
// key. It needs disk.selftest at the computer's site.
func (s *Service) Start(ctx context.Context, c access.Caller, deviceID uuid.UUID, diskKey, action string) (*jobs.Job, error) {
	return s.start(ctx, c, deviceID, diskKey, action, false)
}

func (s *Service) start(ctx context.Context, c access.Caller, deviceID uuid.UUID, diskKey, action string, scheduled bool) (*jobs.Job, error) {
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
	if d.Platform != "linux" && d.Platform != "windows" {
		return nil, apperr.Invalid("deviceId", "Drive self-tests run on Linux and Windows computers; this is not one.")
	}
	if !c.Can(rbac.PermDiskSelfTest, rbac.Site(d.OrganizationID, d.SiteID)) {
		return nil, apperr.Forbidden()
	}
	name, model, err := s.disk(ctx, c, deviceID, diskKey, d.Platform)
	if err != nil {
		return nil, err
	}
	payload, err := json.Marshal(map[string]string{"action": action, "disk": name})
	if err != nil {
		return nil, err
	}
	job := jobs.NativeJob{
		Kind: jobs.KindDiskSelfTest, Name: "Drive " + label + ": " + name, Shell: agentproto.ShellBash, Body: script,
		Args: []string{action, name}, Timeout: timeout, Payload: payload, Perm: rbac.PermDiskSelfTest, Verb: "run drive self-tests",
		Platform: d.Platform, AuditAction: AuditAction,
		Details: map[string]any{"action": action, "disk": name, "model": model, "diskKey": diskKey, "scheduled": scheduled},
	}
	if d.Platform == "windows" {
		// The agent's own handler, through the storage APIs it reads health with.
		params, err := json.Marshal(agentproto.DiskSelfTestParams{Action: action, Disk: name})
		if err != nil {
			return nil, err
		}
		job.Shell, job.Body, job.Args, job.Params = agentproto.ShellNative, agentproto.NativeDiskSelfTest, []string{}, params
	}
	return s.jobs.CreateNativeJob(ctx, c, deviceID, job)
}

// StartAll starts a self-test on every disk of the computer that a test can
// address and whose last reading was not unsupported or unavailable (a virtual
// machine's disk, a container's): the jobs' ids, none when there is no such
// disk. It is the scheduled task's step; the caller is the task's owner, who
// needs disk.selftest as for a test started by hand.
func (s *Service) StartAll(ctx context.Context, c access.Caller, deviceID uuid.UUID, action string) ([]uuid.UUID, error) {
	if action != ActionShort && action != ActionExtended {
		return nil, apperr.Invalid("action", "Choose short or extended.")
	}
	var keys []string
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT disk_key, name FROM device_disk_health
			WHERE device_id = $1 AND missing_since IS NULL AND state IN ('healthy', 'warning', 'failing', 'unknown')
			ORDER BY name`, deviceID)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var key, name string
			if err := rows.Scan(&key, &name); err != nil {
				return err
			}
			if diskName.MatchString(name) || winDisk.MatchString(name) {
				keys = append(keys, key)
			}
		}
		return rows.Err()
	})
	if err != nil {
		return nil, err
	}
	var ids []uuid.UUID
	for _, k := range keys {
		j, err := s.start(ctx, c, deviceID, k, action, true)
		if err != nil {
			return ids, err
		}
		ids = append(ids, j.ID)
	}
	return ids, nil
}

// Diagnose runs one of Windows' diagnostics on a Windows computer: a volume
// scan (ActionChkdsk, with volume, a drive letter and colon) or the memory
// test (ActionMemTest, ActionMemCancel, ActionMemResult). It needs
// disk.selftest at the computer's site. None of them repairs a volume or
// restarts the computer.
func (s *Service) Diagnose(ctx context.Context, c access.Caller, deviceID uuid.UUID, action, volume string) (*jobs.Job, error) {
	f := apperr.Fields{}
	label, limit := "", timeout
	switch action {
	case ActionChkdsk:
		volume = strings.ToUpper(strings.TrimSpace(volume))
		f.Check(driveLetter.MatchString(volume), "volume", "Give a drive letter and a colon, like C:.")
		label, limit = "volume scan "+volume, scanTimeout
	case ActionMemTest:
		label, volume = "schedule the memory test", ""
	case ActionMemCancel:
		label, volume = "cancel the memory test", ""
	case ActionMemResult:
		label, volume = "memory test result", ""
	default:
		f.Add("action", "Choose chkdsk, memtest, memtest_cancel or memtest_result.")
	}
	if err := f.Err(); err != nil {
		return nil, err
	}
	d, err := devices.Lookup(ctx, s.db, c, deviceID)
	if err != nil {
		return nil, err
	}
	if !c.Can(rbac.PermDiskSelfTest, rbac.Site(d.OrganizationID, d.SiteID)) {
		return nil, apperr.Forbidden()
	}
	if d.Platform != "windows" {
		return nil, apperr.Invalid("deviceId", "The volume scan and the memory test run on Windows computers; this is not one.")
	}
	args := []string{action}
	if volume != "" {
		args = append(args, volume)
	}
	payload, err := json.Marshal(map[string]string{"action": action, "volume": volume})
	if err != nil {
		return nil, err
	}
	return s.jobs.CreateNativeJob(ctx, c, deviceID, jobs.NativeJob{
		Kind: jobs.KindDiskSelfTest, Name: "Windows diagnostic: " + label, Shell: agentproto.ShellPowerShell, Body: winScript,
		Args: args, Timeout: limit, Payload: payload, Perm: rbac.PermDiskSelfTest, Verb: "run drive self-tests",
		Platform: "windows", AuditAction: AuditAction,
		Details: map[string]any{"action": action, "volume": volume},
	})
}

// disk reads the system's name and the model of a disk the device's last
// report still lists, and refuses any other.
func (s *Service) disk(ctx context.Context, c access.Caller, device uuid.UUID, key, platform string) (name, model string, err error) {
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
	re, example := diskName, "a Linux disk like sda or nvme0n1"
	if platform == "windows" {
		re, example = winDisk, "a Windows disk like PhysicalDrive1"
	}
	if !re.MatchString(name) {
		return "", "", apperr.Invalid("disk", "This disk's name is not one a self-test can address ("+example+").")
	}
	return name, model, nil
}
