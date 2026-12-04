package redfish

import (
	"context"
	"encoding/json"
	"errors"
	"strings"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Read reads the controller: the computer's health, its temperatures, fans and
// power supplies, and the newest entries of its logs. It sends GET requests
// only (and the session's POST and DELETE). A resource that is not there is
// skipped; a controller that cannot be reached, refuses the account or has a
// different certificate than the pinned one is a failed reading with the
// reason, never an old healthy.
func (c *Client) Read(ctx context.Context) *agentproto.RedfishReport {
	rep := &agentproto.RedfishReport{}
	fail := func(state, reason string, err error) *agentproto.RedfishReport {
		rep.Fingerprint = c.Fingerprint()
		rep.Section = agentproto.Section{State: state, Reason: reason, Detail: clip(err.Error())}
		return rep
	}
	if err := c.open(ctx); err != nil {
		reason := agentproto.ReasonIOError
		switch {
		case errors.Is(err, ErrPin) || strings.Contains(err.Error(), ErrPin.Error()):
			reason = agentproto.ReasonBadChecksum
		case strings.Contains(err.Error(), "refused the account"):
			reason = agentproto.ReasonAccessDenied
		case errors.Is(err, context.DeadlineExceeded):
			reason = agentproto.ReasonTimeout
		}
		return fail(agentproto.FactUnknown, reason, err)
	}
	defer c.close(ctx)

	systems, err := c.members(ctx, "/redfish/v1/Systems")
	if err != nil {
		return fail(agentproto.FactUnknown, agentproto.ReasonBadAnswer, err)
	}
	for _, s := range systems {
		if b, err := c.get(ctx, s); err == nil {
			if info, err := ParseSystem(b); err == nil && rep.Model == "" {
				rep.Model, rep.PowerState, rep.Health = info.Model, info.PowerState, info.Health
			}
		}
		rep.Events = append(rep.Events, c.logs(ctx, s)...)
	}
	chassis, _ := c.members(ctx, "/redfish/v1/Chassis")
	for _, ch := range chassis {
		rep.Sensors = append(rep.Sensors, c.sensors(ctx, ch)...)
		rep.Supplies = append(rep.Supplies, c.supplies(ctx, ch)...)
		rep.Parts = append(rep.Parts, c.batteries(ctx, ch)...)
	}
	for _, s := range systems {
		rep.Parts = append(rep.Parts, c.storage(ctx, s)...)
		rep.Parts = append(rep.Parts, c.memory(ctx, s)...)
	}
	if len(rep.Parts) > agentproto.MaxRedfishParts {
		rep.Parts = rep.Parts[:agentproto.MaxRedfishParts]
	}
	rep.Fingerprint = c.Fingerprint()
	rep.Section = agentproto.Section{State: agentproto.FactRead}
	return rep
}

func clip(s string) string {
	if len(s) > agentproto.MaxHardwareDetail {
		return s[:agentproto.MaxHardwareDetail]
	}
	return s
}

// members lists a collection's members, at most maxMembers.
func (c *Client) members(ctx context.Context, path string) ([]string, error) {
	b, err := c.get(ctx, path)
	if err != nil {
		return nil, err
	}
	m, err := Members(b)
	if len(m) > maxMembers {
		m = m[:maxMembers]
	}
	return m, err
}

// link reads a resource's link to a sub-resource by name ("Thermal", "Power"),
// else "" .
func link(b []byte, name string) string {
	var j map[string]json.RawMessage
	if json.Unmarshal(b, &j) != nil {
		return ""
	}
	var l struct {
		ID string `json:"@odata.id"`
	}
	if json.Unmarshal(j[name], &l) != nil {
		return ""
	}
	return l.ID
}

// sensors reads a chassis' temperatures and fans: the Thermal resource where it
// has one, else its ThermalSubsystem's fans.
func (c *Client) sensors(ctx context.Context, chassis string) []agentproto.Sensor {
	cb, err := c.get(ctx, chassis)
	if err != nil {
		return nil
	}
	if l := link(cb, "Thermal"); l != "" {
		if b, err := c.get(ctx, l); err == nil {
			if s, err := ParseThermal(b); err == nil {
				return s
			}
		}
		return nil
	}
	var out []agentproto.Sensor
	if l := link(cb, "ThermalSubsystem"); l != "" {
		if sb, err := c.get(ctx, l); err == nil {
			if fl := link(sb, "Fans"); fl != "" {
				fans, _ := c.members(ctx, fl)
				for _, f := range fans {
					if b, err := c.get(ctx, f); err == nil {
						if s, ok, err := ParseFan(b); err == nil && ok {
							out = append(out, s)
						}
					}
				}
			}
		}
	}
	return out
}

// supplies reads a chassis' power supplies: the Power resource, else its
// PowerSubsystem's supplies.
func (c *Client) supplies(ctx context.Context, chassis string) []agentproto.PowerSupply {
	cb, err := c.get(ctx, chassis)
	if err != nil {
		return nil
	}
	if l := link(cb, "Power"); l != "" {
		if b, err := c.get(ctx, l); err == nil {
			if p, err := ParsePower(b); err == nil {
				return p
			}
		}
		return nil
	}
	var out []agentproto.PowerSupply
	if l := link(cb, "PowerSubsystem"); l != "" {
		if sb, err := c.get(ctx, l); err == nil {
			if pl := link(sb, "PowerSupplies"); pl != "" {
				ps, _ := c.members(ctx, pl)
				for _, p := range ps {
					if b, err := c.get(ctx, p); err == nil {
						if s, err := ParsePowerSupply(b); err == nil {
							out = append(out, s)
						}
					}
				}
			}
		}
	}
	return out
}

// logs reads the newest entries of a system's log services, at most maxLogPages
// pages each and maxEntries in all.
func (c *Client) logs(ctx context.Context, system string) []agentproto.RedfishEvent {
	sb, err := c.get(ctx, system)
	if err != nil {
		return nil
	}
	ll := link(sb, "LogServices")
	if ll == "" {
		return nil
	}
	services, _ := c.members(ctx, ll)
	var out []agentproto.RedfishEvent
	for _, svc := range services {
		b, err := c.get(ctx, svc)
		if err != nil {
			continue
		}
		next := link(b, "Entries")
		for page := 0; next != "" && page < maxLogPages && len(out) < maxEntries; page++ {
			eb, err := c.get(ctx, next)
			if err != nil {
				break
			}
			ev, n, err := ParseEntries(eb)
			if err != nil {
				break
			}
			out = append(out, ev...)
			next = n
		}
	}
	if len(out) > maxEntries {
		out = out[:maxEntries]
	}
	return out
}
