// Package redfish reads a server's management controller over Redfish
// (DMTF DSP0266), read-only (ADR-0098). The agent that runs it is the site's
// BMC reader; the answers are turned into the hardware report's own sensor,
// power supply and event types, which the server judges.
//
// The parsers are written against the DMTF Redfish mockups (public-rackmount1,
// BSD-3-Clause; see THIRD_PARTY_NOTICES.md), kept in testdata.
package redfish

import (
	"encoding/json"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// status is a resource's Status object.
type status struct {
	State        string `json:"State"`
	Health       string `json:"Health"`
	HealthRollup string `json:"HealthRollup"`
}

// absent reports a state that means there is nothing to read: an empty bay, a
// disabled sensor.
func (s status) absent() bool {
	switch s.State {
	case "Absent", "Disabled", "UnavailableOffline":
		return true
	}
	return false
}

// SystemInfo is what /redfish/v1/Systems/{id} says of the computer.
type SystemInfo struct {
	Model, PowerState, Health string
}

// health is the rollup if the system gave one, else its own health.
func health(s status) string {
	if s.HealthRollup != "" {
		return s.HealthRollup
	}
	return s.Health
}

// ParseSystem reads a computer system resource.
func ParseSystem(b []byte) (SystemInfo, error) {
	var j struct {
		Model      string `json:"Model"`
		PowerState string `json:"PowerState"`
		Status     status `json:"Status"`
	}
	if err := json.Unmarshal(b, &j); err != nil {
		return SystemInfo{}, err
	}
	return SystemInfo{Model: j.Model, PowerState: j.PowerState, Health: health(j.Status)}, nil
}

type temperature struct {
	Name                   string `json:"Name"`
	Status                 status `json:"Status"`
	ReadingCelsius         *int64 `json:"ReadingCelsius"`
	UpperThresholdNonCrit  *int64 `json:"UpperThresholdNonCritical"`
	UpperThresholdCritical *int64 `json:"UpperThresholdCritical"`
	PhysicalContext        string `json:"PhysicalContext"`
}

type fan struct {
	Name         string `json:"Name"`
	FanName      string `json:"FanName"`
	Status       status `json:"Status"`
	Reading      *int64 `json:"Reading"`
	ReadingUnits string `json:"ReadingUnits"`
	SpeedPercent *struct {
		Reading *int64 `json:"Reading"`
	} `json:"SpeedPercent"`
}

type supply struct {
	Name         string `json:"Name"`
	Status       status `json:"Status"`
	Model        string `json:"Model"`
	Manufacturer string `json:"Manufacturer"`
	// Power (classic) says PowerCapacityWatts; PowerSubsystem's supply says
	// PowerCapacityWatts too, as a number or in a nested object it omits.
	PowerCapacityWatts *float64 `json:"PowerCapacityWatts"`
}

func name(n, fallback string) string {
	n = strings.TrimSpace(n)
	if n == "" {
		return fallback
	}
	return n
}

func fact(v *int64) agentproto.Fact {
	if v == nil || *v < 0 {
		return agentproto.Fact{}
	}
	return agentproto.Read(*v)
}

func (t temperature) sensor() (agentproto.Sensor, bool) {
	if t.Status.absent() {
		return agentproto.Sensor{}, false
	}
	s := agentproto.Sensor{Kind: agentproto.SensorTemperature, Name: name(t.Name, "temperature"), High: fact(t.UpperThresholdNonCrit), Critical: fact(t.UpperThresholdCritical)}
	if t.ReadingCelsius == nil {
		s.Value = agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid)
	} else {
		s.Value = agentproto.Read(*t.ReadingCelsius)
	}
	return s, true
}

func (f fan) sensor() (agentproto.Sensor, bool) {
	if f.Status.absent() {
		return agentproto.Sensor{}, false
	}
	s := agentproto.Sensor{Kind: agentproto.SensorFan, Name: name(f.Name, name(f.FanName, "fan")), Fault: f.Status.Health == "Critical"}
	switch {
	case f.Reading != nil && (f.ReadingUnits == "" || f.ReadingUnits == "RPM"):
		s.Value = agentproto.Read(*f.Reading)
	default:
		// A percentage of full speed is not a speed in RPM: not shown as one.
		s.Value = agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid)
	}
	return s, true
}

func (p supply) powerSupply() agentproto.PowerSupply {
	out := agentproto.PowerSupply{Name: name(p.Name, "power supply"), Source: agentproto.SourceRedfish, Manufacturer: p.Manufacturer, Model: p.Model}
	if p.PowerCapacityWatts != nil && *p.PowerCapacityWatts > 0 && *p.PowerCapacityWatts < 1e6 {
		out.MaxWatts = int(*p.PowerCapacityWatts)
	}
	switch {
	case p.Status.State == "Absent":
		out.Status = agentproto.SupplyNotPresent
	case p.Status.Health == "OK":
		out.Status = agentproto.SupplyOK
	case p.Status.Health == "Warning":
		out.Status = agentproto.SupplyNonCrit
	case p.Status.Health == "Critical":
		out.Status = agentproto.SupplyCritical
	default:
		// No health, or one this code does not know, is never OK.
		out.Status = agentproto.SupplyUnknown
	}
	return out
}

// ParseThermal reads the classic Thermal resource: temperatures and fans.
func ParseThermal(b []byte) ([]agentproto.Sensor, error) {
	var j struct {
		Temperatures []temperature `json:"Temperatures"`
		Fans         []fan         `json:"Fans"`
	}
	if err := json.Unmarshal(b, &j); err != nil {
		return nil, err
	}
	var out []agentproto.Sensor
	for _, t := range j.Temperatures {
		if s, ok := t.sensor(); ok {
			out = append(out, s)
		}
	}
	for _, f := range j.Fans {
		if s, ok := f.sensor(); ok {
			out = append(out, s)
		}
	}
	return out, nil
}

// ParseFan reads one Fan resource of a ThermalSubsystem.
func ParseFan(b []byte) (agentproto.Sensor, bool, error) {
	var f fan
	if err := json.Unmarshal(b, &f); err != nil {
		return agentproto.Sensor{}, false, err
	}
	s, ok := f.sensor()
	return s, ok, nil
}

// ParsePower reads the classic Power resource's power supplies.
func ParsePower(b []byte) ([]agentproto.PowerSupply, error) {
	var j struct {
		PowerSupplies []supply `json:"PowerSupplies"`
	}
	if err := json.Unmarshal(b, &j); err != nil {
		return nil, err
	}
	var out []agentproto.PowerSupply
	for _, p := range j.PowerSupplies {
		out = append(out, p.powerSupply())
	}
	return out, nil
}

// ParsePowerSupply reads one PowerSupply resource of a PowerSubsystem.
func ParsePowerSupply(b []byte) (agentproto.PowerSupply, error) {
	var p supply
	if err := json.Unmarshal(b, &p); err != nil {
		return agentproto.PowerSupply{}, err
	}
	return p.powerSupply(), nil
}

// ParseEntries reads a page of a log's entries: the entries and the link to
// the next page ("" at the last). An entry with no id or no time is skipped:
// the server keeps each id once and orders by time.
func ParseEntries(b []byte) ([]agentproto.RedfishEvent, string, error) {
	var j struct {
		Members []struct {
			ID        string `json:"Id"`
			Severity  string `json:"Severity"`
			Created   string `json:"Created"`
			Message   string `json:"Message"`
			EntryCode string `json:"EntryCode"`
		} `json:"Members"`
		Next  string `json:"Members@odata.nextLink"`
		Next2 string `json:"@odata.nextLink"`
	}
	if err := json.Unmarshal(b, &j); err != nil {
		return nil, "", err
	}
	var out []agentproto.RedfishEvent
	for _, m := range j.Members {
		at, err := time.Parse(time.RFC3339, m.Created)
		if m.ID == "" || err != nil {
			continue
		}
		out = append(out, agentproto.RedfishEvent{ID: m.ID, Severity: m.Severity, Created: at.UTC(), Message: m.Message, Code: m.EntryCode})
	}
	next := j.Next
	if next == "" {
		next = j.Next2
	}
	return out, next, nil
}

// Members reads a collection's member links.
func Members(b []byte) ([]string, error) {
	var j struct {
		Members []struct {
			ID string `json:"@odata.id"`
		} `json:"Members"`
	}
	if err := json.Unmarshal(b, &j); err != nil {
		return nil, err
	}
	var out []string
	for _, m := range j.Members {
		if m.ID != "" {
			out = append(out, m.ID)
		}
	}
	return out, nil
}
