package automation

import (
	"time"

	"github.com/google/uuid"
)

// Event kinds a trigger node can listen for (ADR-0093).
const (
	EventAlert         = "alert"
	EventDeviceOnline  = "device_online"
	EventDeviceOffline = "device_offline"
	EventDeviceAdded   = "device_added"
	EventDeviceRemoved = "device_removed"
	EventSchedule      = "schedule"
	EventManual        = "manual"
)

// triggerKinds lists the kinds a trigger node may have.
var triggerKinds = []string{
	EventAlert, EventDeviceOnline, EventDeviceOffline, EventDeviceAdded, EventDeviceRemoved, EventSchedule, EventManual,
}

// Event is something that happened, which may start a workflow.
type Event interface {
	// Kind is one of the Event constants.
	Kind() string
	// DeviceID is the device the event is about; uuid.Nil for none.
	DeviceID() uuid.UUID
	// OrganizationID is the organization the event belongs to.
	OrganizationID() uuid.UUID
	// Fields are the event's facts, as conditions' expressions read them
	// and as the execution records them.
	Fields() map[string]any
}

// AlertEvent is an alert opening on a device.
type AlertEvent struct {
	AlertID    uuid.UUID
	Device     uuid.UUID
	Org        uuid.UUID
	AlertKind  string // the policy's condition: offline, cpu, ...
	Severity   string
	AlertTitle string
}

func (e AlertEvent) Kind() string              { return EventAlert }
func (e AlertEvent) DeviceID() uuid.UUID       { return e.Device }
func (e AlertEvent) OrganizationID() uuid.UUID { return e.Org }
func (e AlertEvent) Fields() map[string]any {
	return map[string]any{
		"alertId": e.AlertID.String(), "alertKind": e.AlertKind, "severity": e.Severity, "alertName": e.AlertTitle,
	}
}

// DeviceEvent is a device coming online or going offline, or being added or
// removed. Which one is Type, one of the device event kinds.
type DeviceEvent struct {
	Type   string
	Device uuid.UUID
	Org    uuid.UUID
}

func (e DeviceEvent) Kind() string              { return e.Type }
func (e DeviceEvent) DeviceID() uuid.UUID       { return e.Device }
func (e DeviceEvent) OrganizationID() uuid.UUID { return e.Org }
func (e DeviceEvent) Fields() map[string]any    { return map[string]any{} }

// ScheduleEvent is a workflow's schedule coming due. It starts only the
// workflow it names.
type ScheduleEvent struct {
	Workflow uuid.UUID
	Org      uuid.UUID
	At       time.Time
}

func (e ScheduleEvent) Kind() string              { return EventSchedule }
func (e ScheduleEvent) DeviceID() uuid.UUID       { return uuid.Nil }
func (e ScheduleEvent) OrganizationID() uuid.UUID { return e.Org }
func (e ScheduleEvent) Fields() map[string]any {
	return map[string]any{"scheduledFor": e.At.UTC().Format(time.RFC3339)}
}

// WorkflowID is the workflow the event is for.
func (e ScheduleEvent) WorkflowID() uuid.UUID { return e.Workflow }

// ManualEvent is a person running a workflow by hand, optionally against one
// device.
type ManualEvent struct {
	Workflow uuid.UUID
	Org      uuid.UUID
	Device   uuid.UUID
	By       string
}

func (e ManualEvent) Kind() string              { return EventManual }
func (e ManualEvent) DeviceID() uuid.UUID       { return e.Device }
func (e ManualEvent) OrganizationID() uuid.UUID { return e.Org }
func (e ManualEvent) Fields() map[string]any    { return map[string]any{"by": e.By} }

// WorkflowID is the workflow the event is for.
func (e ManualEvent) WorkflowID() uuid.UUID { return e.Workflow }

// targeted is implemented by events that start one workflow only.
type targeted interface{ WorkflowID() uuid.UUID }

// eventRecord is how an event is stored with its execution.
func eventRecord(e Event) map[string]any {
	m := map[string]any{"kind": e.Kind(), "organizationId": e.OrganizationID().String()}
	if d := e.DeviceID(); d != uuid.Nil {
		m["deviceId"] = d.String()
	}
	if t, ok := e.(targeted); ok {
		m["workflowId"] = t.WorkflowID().String()
	}
	for k, v := range e.Fields() {
		m[k] = v
	}
	return m
}
