package app

import (
	"context"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/automation"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/mailer"
	"github.com/paulmataruso/easyrmm/server/internal/mailserver"
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
)

// jobScripts lets automations run library scripts as jobs (ADR-0093).
type jobScripts struct{ jobs *jobs.Service }

func (j jobScripts) RunScript(ctx context.Context, _, device, script uuid.UUID, args []string) (uuid.UUID, error) {
	job, err := j.jobs.CreateJob(ctx, access.System("automation"), jobs.JobInput{ScriptID: script, DeviceIDs: []uuid.UUID{device}, Args: args})
	if err != nil {
		return uuid.Nil, err
	}
	return job.ID, nil
}

// alertQuieter lets automations acknowledge the alert that started them.
type alertQuieter struct{ mon *monitoring.Service }

func (a alertQuieter) Suppress(ctx context.Context, alert uuid.UUID) error {
	_, err := a.mon.Acknowledge(ctx, access.System("automation"), alert)
	return err
}

// automationMailer adapts *mailserver.Service to automation.Mailer.
type automationMailer struct{ mail *mailserver.Service }

func (m automationMailer) SendNotification(ctx context.Context, _ uuid.UUID, to []string, subject, body string) error {
	_, err := m.mail.SendNotification(ctx, to, mailer.Message{Subject: subject, Text: body})
	return err
}

// followAlerts hands every alert an evaluation opens to the engine.
func followAlerts(mon *monitoring.Service, eng *automation.Engine) {
	mon.OnOpened(func(_ context.Context, opened []monitoring.OpenedAlert) {
		for _, a := range opened {
			eng.Emit(automation.AlertEvent{AlertID: a.ID, Device: a.DeviceID, Org: a.OrganizationID, AlertKind: a.Kind, Severity: a.Severity, AlertTitle: a.Name})
		}
	})
}

// followDevices hands the device events the agents' service sees (added,
// removed, back online) to the engine. The engine itself announces devices
// going offline.
func followDevices(ag *agents.Service, eng *automation.Engine) {
	ag.OnDeviceEvent(func(kind string, org, device uuid.UUID) {
		eng.Emit(automation.DeviceEvent{Type: kind, Device: device, Org: org})
	})
}
