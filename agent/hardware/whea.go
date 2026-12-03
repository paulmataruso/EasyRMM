package hardware

import (
	"encoding/xml"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Windows hardware error events (ADR-0065, slice 4): the System log's
// Microsoft-Windows-WHEA-Logger events of the last week, counted by their
// level. The Windows Hardware Error Architecture logs corrected errors
// (machine checks and PCIe errors the hardware fixed) as Warning or
// Information events, and uncorrected ones (a fatal machine check, a fatal
// PCIe error) as Error or Critical events. Counting by level rather than by
// event ID is what the ADR leaves open ("which event IDs mean what is to be
// confirmed"), and needs no list of IDs that could go stale.

// wheaWindow is how far back the events are counted.
const wheaWindow = 7 * 24 * time.Hour

// wheaMaxEvents bounds how many events one reading counts: a flood of
// corrected errors need not be read to the end to be a flood.
const wheaMaxEvents = 5000

// wheaQuery is the XPath the System log is asked for.
const wheaQuery = `*[System[Provider[@Name='Microsoft-Windows-WHEA-Logger'] and TimeCreated[timediff(@SystemTime) <= 604800000]]]`

// wheaEvent is the part of an event's XML that is read.
type wheaEvent struct {
	ID    int
	Level int
	At    time.Time
}

type eventXML struct {
	System struct {
		EventID     int `xml:"EventID"`
		Level       int `xml:"Level"`
		TimeCreated struct {
			SystemTime string `xml:"SystemTime,attr"`
		} `xml:"TimeCreated"`
	} `xml:"System"`
}

// parseWHEAEvent reads one event's rendered XML.
func parseWHEAEvent(b []byte) (wheaEvent, error) {
	var e eventXML
	if err := xml.Unmarshal(b, &e); err != nil {
		return wheaEvent{}, err
	}
	at, _ := time.Parse(time.RFC3339Nano, e.System.TimeCreated.SystemTime)
	return wheaEvent{ID: e.System.EventID, Level: e.System.Level, At: at}, nil
}

// tallyWHEA counts events, newest first, as a report: levels 1 (Critical)
// and 2 (Error) are uncorrected, the rest corrected.
func tallyWHEA(events []wheaEvent, truncated bool) *agentproto.WHEAReport {
	var corrected, uncorrected int64
	rep := &agentproto.WHEAReport{Section: agentproto.Section{State: agentproto.FactRead}, WindowHours: int(wheaWindow.Hours())}
	for _, e := range events {
		if e.Level == 1 || e.Level == 2 {
			uncorrected++
		} else {
			corrected++
		}
		if rep.LatestAt == nil || e.At.After(*rep.LatestAt) {
			at := e.At
			if !at.IsZero() {
				rep.LatestAt, rep.LatestID = &at, e.ID
			}
		}
	}
	rep.Corrected, rep.Uncorrected = agentproto.Read(corrected), agentproto.Read(uncorrected)
	if truncated {
		rep.Detail = "Counted the newest events only; there are more."
	}
	return rep
}
