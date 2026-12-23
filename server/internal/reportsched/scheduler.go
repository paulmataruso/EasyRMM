// Package reportsched mails reports on a schedule: a saved report, its
// filters, recipients and when it runs. It runs as the user who saved it.
package reportsched

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"html/template"
	"log/slog"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/mailer"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/reports"
	"github.com/paulmataruso/easyrmm/server/internal/schedule"
)

// Scheduled report limits and formats.
const (
	FormatCSV  = "csv"
	FormatHTML = "html"
	// MaxRecipients is the most addresses a scheduled report is mailed to.
	MaxRecipients = 20
	// MaxScheduled is the most scheduled reports one list returns.
	MaxScheduled = 500
	// htmlRows is how many rows an HTML report holds in the mail; the CSV
	// format sends every row.
	htmlRows = 500
	// Tick is how often the scheduler looks for due reports.
	Tick = 30 * time.Second
)

// Params are the filters a scheduled report runs with, as the console's
// report page has them. The organization and site come from the schedule.
type Params struct {
	Platform    string `json:"platform,omitempty"`
	Search      string `json:"q,omitempty"`
	Days        int    `json:"days,omitempty"`
	OfflineDays int    `json:"offlineDays,omitempty"`
	DiskPercent int    `json:"diskPercent,omitempty"`
	Severity    string `json:"severity,omitempty"`
	Compliance  string `json:"compliance,omitempty"`
	Category    string `json:"category,omitempty"`
	Result      string `json:"result,omitempty"`
	Posture     string `json:"posture,omitempty"`
	Warranty    string `json:"warranty,omitempty"`
	Support     string `json:"support,omitempty"`
	// Breakdown is for the device counts. A schedule names no month: each
	// send covers the last full one.
	Breakdown string `json:"breakdown,omitempty"`
}

func (p Params) query(org uuid.UUID, site *uuid.UUID) reports.Query {
	q := reports.Query{OrganizationID: org, Platform: p.Platform, Search: p.Search, Days: p.Days, OfflineDays: p.OfflineDays,
		DiskPercent: p.DiskPercent, Severity: p.Severity, Compliance: p.Compliance, Category: p.Category,
		Result: p.Result, Posture: p.Posture,
		Warranty: p.Warranty, Support: p.Support, Breakdown: p.Breakdown}
	if site != nil {
		q.SiteID = *site
	}
	return q
}

// ScheduledReport is a report that is mailed on a schedule.
type ScheduledReport struct {
	ID               uuid.UUID         `json:"id"`
	OrganizationID   uuid.UUID         `json:"organizationId"`
	OrganizationName string            `json:"organizationName"`
	SiteID           *uuid.UUID        `json:"siteId"`
	SiteName         string            `json:"siteName"`
	Name             string            `json:"name"`
	ReportName       string            `json:"reportName"`
	Params           Params            `json:"params"`
	Schedule         schedule.Schedule `json:"schedule"`
	Timezone         string            `json:"timezone"`
	Recipients       []string          `json:"recipients"`
	Format           string            `json:"format"`
	Enabled          bool              `json:"enabled"`
	CreatedBy        uuid.UUID         `json:"createdBy"`
	CreatedByEmail   string            `json:"createdByEmail"`
	NextRunAt        *time.Time        `json:"nextRunAt"`
	LastRunAt        *time.Time        `json:"lastRunAt"`
	// LastStatus is sent, failed, or empty before the first run.
	LastStatus string    `json:"lastStatus"`
	LastDetail string    `json:"lastDetail"`
	CreatedAt  time.Time `json:"createdAt"`
	UpdatedAt  time.Time `json:"updatedAt"`
}

func (r *ScheduledReport) resource() rbac.Resource {
	if r.SiteID != nil {
		return rbac.Site(r.OrganizationID, *r.SiteID)
	}
	return rbac.Org(r.OrganizationID)
}

func (r *ScheduledReport) loc() *time.Location {
	if l, err := time.LoadLocation(r.Timezone); err == nil {
		return l
	}
	return time.UTC
}

// ScheduledInput is what a scheduled report is saved with. A change cannot
// move the report to another organization or site.
type ScheduledInput struct {
	OrganizationID uuid.UUID         `json:"organizationId"`
	SiteID         *uuid.UUID        `json:"siteId"`
	Name           string            `json:"name"`
	ReportName     string            `json:"reportName"`
	Params         Params            `json:"params"`
	Schedule       schedule.Schedule `json:"schedule"`
	Recipients     []string          `json:"recipients"`
	Format         string            `json:"format"`
	// Enabled defaults to true when creating and to unchanged when updating.
	Enabled *bool `json:"enabled"`
}

// Sender mails a notification message to each recipient
// (mailserver.Service).
type Sender interface {
	SendNotification(ctx context.Context, to []string, msg mailer.Message) ([]mailer.Outcome, error)
}

// Principals loads a user's permissions as they are now.
type Principals interface {
	LoadPrincipal(ctx context.Context, userID uuid.UUID) (*rbac.Principal, error)
}

// Scheduler keeps scheduled reports and sends them when they fall due. A
// report runs as the user who last saved it, with that user's permissions as
// they are at the time.
type Scheduler struct {
	db         *database.DB
	audit      *audit.Logger
	reports    *reports.Service
	principals Principals
	scopeOf    func(*rbac.Principal) database.Scope
	mail       Sender
	log        *slog.Logger
	now        func() time.Time
}

// NewScheduler returns a Scheduler. scopeOf derives a principal's database
// scope (auth.DataScope).
func NewScheduler(db *database.DB, auditLog *audit.Logger, svc *reports.Service, principals Principals, scopeOf func(*rbac.Principal) database.Scope, mail Sender, log *slog.Logger) *Scheduler {
	return &Scheduler{db: db, audit: auditLog, reports: svc, principals: principals, scopeOf: scopeOf, mail: mail, log: log, now: time.Now}
}

const scheduledSelect = `SELECT r.id, r.organization_id, o.name, r.site_id, coalesce(si.name, ''), r.name, r.report_name, r.params,
	r.schedule, coalesce(si.timezone, o.timezone), r.recipients, r.format, r.enabled, r.created_by, coalesce(u.email, ''),
	r.next_run_at, r.last_run_at, coalesce(r.last_status, ''), r.last_detail, r.created_at, r.updated_at
	FROM scheduled_reports r JOIN organizations o ON o.id = r.organization_id
	LEFT JOIN sites si ON si.id = r.site_id LEFT JOIN users u ON u.id = r.created_by`

func scanScheduled(row pgx.Row) (*ScheduledReport, error) {
	var r ScheduledReport
	err := row.Scan(&r.ID, &r.OrganizationID, &r.OrganizationName, &r.SiteID, &r.SiteName, &r.Name, &r.ReportName, &r.Params,
		&r.Schedule, &r.Timezone, &r.Recipients, &r.Format, &r.Enabled, &r.CreatedBy, &r.CreatedByEmail,
		&r.NextRunAt, &r.LastRunAt, &r.LastStatus, &r.LastDetail, &r.CreatedAt, &r.UpdatedAt)
	return &r, err
}

// check validates a scheduled report's fields and returns the cleaned
// schedule; it cleans the other fields in place.
func (s *Scheduler) check(in *ScheduledInput) (schedule.Schedule, error) {
	f := apperr.Fields{}
	in.Name = strings.TrimSpace(in.Name)
	f.Check(len(in.Name) >= 1 && len(in.Name) <= 200, "name", "Enter a name of up to 200 characters.")
	f.Check(in.OrganizationID != uuid.Nil, "organizationId", "Choose an organization.")
	if in.Format == "" {
		in.Format = FormatCSV
	}
	f.Check(in.Format == FormatCSV || in.Format == FormatHTML, "format", "Choose csv or html.")
	q := in.Params.query(in.OrganizationID, in.SiteID)
	if _, err := reports.Validate(in.ReportName, &q); err != nil {
		return schedule.Schedule{}, err
	}
	in.Params.Days = q.Days
	seen := map[string]bool{}
	var rcpt []string
	for _, a := range in.Recipients {
		a = strings.TrimSpace(a)
		if !mailer.BareAddress(a) {
			f.Add("recipients", "Enter plain email addresses, such as name@example.com.")
			break
		}
		if k := strings.ToLower(a); !seen[k] {
			seen[k] = true
			rcpt = append(rcpt, a)
		}
	}
	in.Recipients = rcpt
	f.Check(len(rcpt) >= 1 && len(rcpt) <= MaxRecipients, "recipients", "Enter 1 to "+strconv.Itoa(MaxRecipients)+" email addresses.")
	sched, err := in.Schedule.Clean(s.now())
	if err != nil {
		return sched, err
	}
	return sched, f.Err()
}

func zone(ctx context.Context, tx pgx.Tx, org uuid.UUID, site *uuid.UUID) (string, error) {
	var tz string
	q, args := `SELECT timezone FROM organizations WHERE id = $1`, []any{org}
	if site != nil {
		q, args = `SELECT timezone FROM sites WHERE id = $2 AND organization_id = $1`, append(args, *site)
	}
	err := tx.QueryRow(ctx, q, args...).Scan(&tz)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", apperr.Invalid("organizationId", "That organization or site does not exist.")
	}
	return tz, err
}

func (s *Scheduler) auditTx(ctx context.Context, tx pgx.Tx, actor audit.Actor, action string, r *ScheduledReport, outcome audit.Outcome, extra map[string]any) error {
	d := map[string]any{"name": r.Name, "report": r.ReportName, "format": r.Format, "schedule": r.Schedule.Kind,
		"recipients": len(r.Recipients), "enabled": r.Enabled}
	for k, v := range extra {
		d[k] = v
	}
	e := audit.Event{Actor: actor, Action: action, OrganizationID: r.OrganizationID, TargetType: "scheduled_report",
		TargetID: r.ID.String(), Outcome: outcome, Details: d}
	if r.SiteID != nil {
		e.SiteID = *r.SiteID
	}
	return s.audit.Write(ctx, tx, e)
}

func requireManage(c access.Caller, r *ScheduledReport) error {
	if c.Principal == nil {
		return apperr.Forbidden()
	}
	res := r.resource()
	if err := c.Require(rbac.PermReportManage, res); err != nil {
		return err
	}
	return c.Require(rbac.PermReportView, res)
}

// nextRun is the first occurrence after now, nil when there is none or the
// report is disabled.
func (r *ScheduledReport) nextRun(now time.Time) *time.Time {
	if !r.Enabled {
		return nil
	}
	if t, ok := r.Schedule.Next(r.loc(), now); ok {
		return &t
	}
	return nil
}

// Create saves a scheduled report.
func (s *Scheduler) Create(ctx context.Context, c access.Caller, in ScheduledInput) (*ScheduledReport, error) {
	if c.Principal == nil {
		return nil, apperr.Forbidden()
	}
	sched, err := s.check(&in)
	if err != nil {
		return nil, err
	}
	r := &ScheduledReport{OrganizationID: in.OrganizationID, SiteID: in.SiteID, Name: in.Name, ReportName: in.ReportName,
		Params: in.Params, Schedule: sched, Recipients: in.Recipients, Format: in.Format, Enabled: in.Enabled == nil || *in.Enabled}
	if err := requireManage(c, r); err != nil {
		return nil, err
	}
	if perm, _ := reports.Validate(in.ReportName, &reports.Query{}); !c.Can(perm, r.resource()) {
		return nil, apperr.Forbidden()
	}
	var out *ScheduledReport
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		tz, err := zone(ctx, tx, r.OrganizationID, r.SiteID)
		if err != nil {
			return err
		}
		r.Timezone = tz
		next := r.nextRun(s.now())
		if r.Enabled && next == nil {
			return apperr.Invalid("schedule", "That time has already passed.")
		}
		var id uuid.UUID
		if err := tx.QueryRow(ctx, `INSERT INTO scheduled_reports (organization_id, site_id, name, report_name, params, schedule, timezone,
			recipients, format, enabled, created_by, next_run_at) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12) RETURNING id`,
			r.OrganizationID, r.SiteID, r.Name, r.ReportName, r.Params, r.Schedule, tz, r.Recipients, r.Format, r.Enabled, c.Actor.ID, next).Scan(&id); err != nil {
			return err
		}
		if out, err = scanScheduled(tx.QueryRow(ctx, scheduledSelect+` WHERE r.id = $1`, id)); err != nil {
			return err
		}
		return s.auditTx(ctx, tx, c.Actor, "report.schedule.create", out, audit.Success, nil)
	})
	return out, err
}

// Update replaces a scheduled report's settings. Saving makes the caller its
// owner: the report runs with that user's permissions from then on.
func (s *Scheduler) Update(ctx context.Context, c access.Caller, id uuid.UUID, in ScheduledInput) (*ScheduledReport, error) {
	var out *ScheduledReport
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		cur, err := scanScheduled(tx.QueryRow(ctx, scheduledSelect+` WHERE r.id = $1 FOR UPDATE OF r`, id))
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		} else if err != nil {
			return err
		}
		if err := requireManage(c, cur); err != nil {
			return err
		}
		in.OrganizationID, in.SiteID = cur.OrganizationID, cur.SiteID
		sched, err := s.check(&in)
		if err != nil {
			return err
		}
		if perm, _ := reports.Validate(in.ReportName, &reports.Query{}); !c.Can(perm, cur.resource()) {
			return apperr.Forbidden()
		}
		cur.Name, cur.ReportName, cur.Params, cur.Schedule, cur.Recipients, cur.Format = in.Name, in.ReportName, in.Params, sched, in.Recipients, in.Format
		if in.Enabled != nil {
			cur.Enabled = *in.Enabled
		}
		next := cur.nextRun(s.now())
		if cur.Enabled && next == nil {
			return apperr.Invalid("schedule", "That time has already passed.")
		}
		if _, err := tx.Exec(ctx, `UPDATE scheduled_reports SET name = $2, report_name = $3, params = $4, schedule = $5, recipients = $6,
			format = $7, enabled = $8, next_run_at = $9, created_by = $10 WHERE id = $1`,
			id, cur.Name, cur.ReportName, cur.Params, cur.Schedule, cur.Recipients, cur.Format, cur.Enabled, next, c.Actor.ID); err != nil {
			return err
		}
		if out, err = scanScheduled(tx.QueryRow(ctx, scheduledSelect+` WHERE r.id = $1`, id)); err != nil {
			return err
		}
		return s.auditTx(ctx, tx, c.Actor, "report.schedule.update", out, audit.Success, nil)
	})
	return out, err
}

// Delete removes a scheduled report.
func (s *Scheduler) Delete(ctx context.Context, c access.Caller, id uuid.UUID) error {
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		cur, err := scanScheduled(tx.QueryRow(ctx, scheduledSelect+` WHERE r.id = $1 FOR UPDATE OF r`, id))
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		} else if err != nil {
			return err
		}
		if err := requireManage(c, cur); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM scheduled_reports WHERE id = $1`, id); err != nil {
			return err
		}
		return s.auditTx(ctx, tx, c.Actor, "report.schedule.delete", cur, audit.Success, nil)
	})
}

// Get returns one scheduled report the caller may manage.
func (s *Scheduler) Get(ctx context.Context, c access.Caller, id uuid.UUID) (*ScheduledReport, error) {
	var out *ScheduledReport
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		r, err := scanScheduled(tx.QueryRow(ctx, scheduledSelect+` WHERE r.id = $1`, id))
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		} else if err != nil {
			return err
		}
		if !c.Can(rbac.PermReportManage, r.resource()) {
			return apperr.NotFound()
		}
		out = r
		return nil
	})
	return out, err
}

// List returns the scheduled reports the caller may manage, for one
// organization or site, or with nil ids every one.
func (s *Scheduler) List(ctx context.Context, c access.Caller, org, site uuid.UUID) ([]*ScheduledReport, error) {
	out := []*ScheduledReport{}
	if !c.CanAnywhere(rbac.PermReportManage) {
		return out, nil
	}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, scheduledSelect+` WHERE ($1 = '00000000-0000-0000-0000-000000000000'::uuid OR r.organization_id = $1)
			AND ($2 = '00000000-0000-0000-0000-000000000000'::uuid OR r.site_id = $2) ORDER BY lower(r.name), r.id LIMIT $3`, org, site, MaxScheduled)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			r, err := scanScheduled(rows)
			if err != nil {
				return err
			}
			if c.Can(rbac.PermReportManage, r.resource()) {
				out = append(out, r)
			}
		}
		return rows.Err()
	})
	return out, err
}

// RunNow sends a scheduled report at once, as the caller, to its
// recipients. The schedule is not changed.
func (s *Scheduler) RunNow(ctx context.Context, c access.Caller, id uuid.UUID) (*ScheduledReport, error) {
	r, err := s.Get(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if err := requireManage(c, r); err != nil {
		return nil, err
	}
	if err := s.deliver(ctx, c, r, true); err != nil {
		return nil, err
	}
	return s.Get(ctx, c, id)
}

// Run sends due reports until ctx ends.
func (s *Scheduler) Run(ctx context.Context) {
	tick := time.NewTicker(Tick)
	defer tick.Stop()
	for {
		if err := s.Fire(ctx); err != nil && ctx.Err() == nil {
			s.log.Error("reports: sending due scheduled reports failed", "error", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
		}
	}
}

// Fire claims the reports that are due and sends them. A report that fell
// due while the server was down is sent once, not once for each missed
// occurrence. Several servers may call it at once: a report is claimed under
// a row lock, which moves it to its next occurrence.
func (s *Scheduler) Fire(ctx context.Context) error {
	var due []*ScheduledReport
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		now := s.now()
		rows, err := tx.Query(ctx, scheduledSelect+` WHERE r.enabled AND r.next_run_at <= $1 ORDER BY r.next_run_at LIMIT 100 FOR UPDATE OF r SKIP LOCKED`, now)
		if err != nil {
			return err
		}
		for rows.Next() {
			r, err := scanScheduled(rows)
			if err != nil {
				rows.Close()
				return err
			}
			due = append(due, r)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		for _, r := range due {
			if _, err := tx.Exec(ctx, `UPDATE scheduled_reports SET next_run_at = $2, last_run_at = $3 WHERE id = $1`, r.ID, r.nextRun(now), now); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return err
	}
	for _, r := range due {
		c, bad := s.owner(ctx, r)
		if bad != "" {
			s.record(ctx, r, "failed", bad)
			continue
		}
		_ = s.deliver(ctx, c, r, false)
	}
	return nil
}

// owner is the caller a scheduled run acts as: the user who saved the
// report, if their account is active and they may still manage it.
func (s *Scheduler) owner(ctx context.Context, r *ScheduledReport) (c access.Caller, bad string) {
	var status string
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT status FROM users WHERE id = $1`, r.CreatedBy).Scan(&status)
	}); err != nil || status != "active" {
		return c, "The user who saved this report no longer has an active account."
	}
	p, err := s.principals.LoadPrincipal(ctx, r.CreatedBy)
	if err != nil {
		return c, "The owner's permissions could not be read."
	}
	c = access.User(p, s.scopeOf(p), audit.Actor{Type: audit.ActorUser, ID: r.CreatedBy, Label: r.CreatedByEmail + " (scheduled report " + r.Name + ")"})
	if !c.Can(rbac.PermReportManage, r.resource()) {
		return c, "The owner may no longer manage scheduled reports here."
	}
	return c, ""
}

// deliver runs the report as c and mails it, recording how it went. A manual
// run returns the failure; a scheduled one only records it.
func (s *Scheduler) deliver(ctx context.Context, c access.Caller, r *ScheduledReport, manual bool) error {
	detail, err := s.send(ctx, c, r)
	status := "sent"
	if err != nil {
		status, detail = "failed", err.Error()
		var ae *apperr.Error
		if errors.As(err, &ae) {
			detail = ae.Message
		}
		s.log.Warn("reports: scheduled report not sent", "report", r.ID, "error", err)
	}
	s.record(ctx, r, status, detail)
	action := "report.schedule.send"
	if manual {
		action = "report.schedule.run"
	}
	outcome := audit.Success
	if err != nil {
		outcome = audit.Failure
	}
	ctx = context.WithoutCancel(ctx)
	_ = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return s.auditTx(ctx, tx, c.Actor, action, r, outcome, map[string]any{"status": status})
	})
	if err != nil && manual {
		return apperr.Unavailable("report_not_sent", "The report could not be sent: "+detail)
	}
	return nil
}

func (s *Scheduler) record(ctx context.Context, r *ScheduledReport, status, detail string) {
	if len(detail) > 1000 {
		detail = detail[:1000]
	}
	ctx = context.WithoutCancel(ctx)
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE scheduled_reports SET last_run_at = $2, last_status = $3, last_detail = $4 WHERE id = $1`, r.ID, s.now(), status, detail)
		return err
	})
	if err != nil {
		s.log.Error("reports: recording a scheduled report's outcome failed", "report", r.ID, "error", err)
	}
}

// send builds the mail and sends it; detail says what was sent.
func (s *Scheduler) send(ctx context.Context, c access.Caller, r *ScheduledReport) (string, error) {
	rep, err := s.reports.Export(ctx, c, r.ReportName, r.Params.query(r.OrganizationID, r.SiteID))
	if err != nil {
		return "", err
	}
	msg, err := Message(r.Name, rep, r.Format)
	if err != nil {
		return "", err
	}
	outs, err := s.mail.SendNotification(ctx, r.Recipients, msg)
	if err != nil {
		return "", err
	}
	if err := mailer.FirstError(outs); err != nil {
		return "", err
	}
	return fmt.Sprintf("Sent %d rows to %d recipients.", rep.Total, len(r.Recipients)), nil
}

var htmlReport = template.Must(template.New("report").Parse(`<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><title>{{.Title}}</title></head>
<body style="font-family:-apple-system,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;font-size:14px;color:#1b2230">
<h2 style="margin:0 0 4px">{{.Title}}</h2>
<p style="margin:0 0 16px;color:#5b6678">{{.Name}} &middot; {{.Generated}} &middot; {{.Total}} rows{{if .Cut}} (showing the first {{.Shown}}){{end}}</p>
<table cellpadding="6" cellspacing="0" style="border-collapse:collapse;border:1px solid #dde2ea">
<tr>{{range .Head}}<th align="left" style="border:1px solid #dde2ea;background:#f3f5f8">{{.}}</th>{{end}}</tr>
{{range .Rows}}<tr>{{range .}}<td style="border:1px solid #dde2ea">{{.}}</td>{{end}}</tr>
{{end}}</table>
</body></html>
`))

// Message builds the mail for a report: the CSV as an attachment, or an HTML
// table in the body.
func Message(name string, rep *reports.Report, format string) (mailer.Message, error) {
	generated := rep.GeneratedAt.UTC().Format("2006-01-02 15:04 UTC")
	text := fmt.Sprintf("%s: %s, generated %s, %d rows.", name, rep.Title, generated, rep.Total)
	if rep.Truncated {
		text += " The report was cut short at " + strconv.Itoa(reports.MaxRows) + " rows."
	}
	msg := mailer.Message{Subject: "EasyRMM report: " + name + " (" + rep.Title + ")", Text: text}
	var buf bytes.Buffer
	if format != FormatHTML {
		if err := reports.WriteCSV(&buf, rep); err != nil {
			return msg, err
		}
		msg.Attachments = []mailer.Attachment{{Name: reports.FileName(rep), ContentType: "text/csv; charset=utf-8", Data: buf.Bytes()}}
		return msg, nil
	}
	head := make([]string, len(rep.Columns))
	for i, col := range rep.Columns {
		head[i] = col.Label
	}
	rows := rep.Rows[:min(len(rep.Rows), htmlRows)]
	table := make([][]string, len(rows))
	for i, row := range rows {
		table[i] = make([]string, len(rep.Columns))
		for j := range table[i] {
			if j < len(row) {
				table[i][j] = reports.DisplayCell(row[j], rep.Columns[j].Type)
			}
		}
	}
	err := htmlReport.Execute(&buf, map[string]any{"Title": rep.Title, "Name": name, "Generated": generated,
		"Total": rep.Total, "Cut": len(rows) < rep.Total, "Shown": len(rows), "Head": head, "Rows": table})
	msg.HTML = buf.String()
	return msg, err
}
