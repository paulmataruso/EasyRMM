package inventory

import (
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// wmiQuery runs a WQL query in a namespace and returns the named properties of
// each object, as text. It fails when the namespace or class is not there.
type wmiQuery func(namespace, wql string, props []string) ([]map[string]string, error)

// readWarranty reads what a computer itself keeps of its warranty (ADR-0118),
// nil for makers whose computers keep nothing EasyRMM reads. No maker's tool
// is installed or run: only what one already wrote is read.
func readWarranty(sys agentproto.SystemInfo, query wmiQuery) *agentproto.WarrantyFact {
	if sys.Virtualization != "" {
		return nil
	}
	switch maker := strings.ToLower(sys.Manufacturer); {
	case strings.HasPrefix(maker, "lenovo"):
		return writtenWarranty(query, agentproto.WarrantyToolLenovo, `root\Lenovo`, "Lenovo_WarrantyInformation", "StartDate", "EndDate",
			"Lenovo Commercial Vantage has not written the warranty on this computer. Its \"Write warranty information to WMI\" policy does that.")
	case strings.HasPrefix(maker, "dell"), strings.HasPrefix(maker, "alienware"):
		return writtenWarranty(query, agentproto.WarrantyToolDell, `root\dcim\sysman`, "DCIM_AssetWarrantyInformation", "WarrantyStartDate", "WarrantyEndDate",
			"Dell Command | Monitor has no warranty information on this computer.")
	case strings.HasPrefix(maker, "hp"), strings.HasPrefix(maker, "hewlett"):
		// HP's firmware keeps the day the computer was built, not its
		// warranty.
		rows, err := query(`root\HP\InstrumentedBIOS`, "SELECT Value FROM HP_BIOSSetting WHERE Name = 'Born On Date'", []string{"Value"})
		if err != nil || len(rows) == 0 {
			return nil
		}
		if d := warrantyDate(rows[0]["Value"]); d != "" {
			return &agentproto.WarrantyFact{Tool: agentproto.WarrantyToolHP, ShipDate: d}
		}
	}
	return nil
}

// writtenWarranty reads the warranty records a maker's tool wrote to WMI: the
// latest end wins, across every warranty bought.
func writtenWarranty(query wmiQuery, tool, namespace, class, startProp, endProp, absent string) *agentproto.WarrantyFact {
	rows, err := query(namespace, fmt.Sprintf("SELECT %s, %s FROM %s", startProp, endProp, class), []string{startProp, endProp})
	if err != nil || len(rows) == 0 {
		return &agentproto.WarrantyFact{State: agentproto.FactUnavailable, Tool: tool, Reason: absent}
	}
	var starts, ends []string
	for _, r := range rows {
		if d := warrantyDate(r[startProp]); d != "" {
			starts = append(starts, d)
		}
		if d := warrantyDate(r[endProp]); d != "" {
			ends = append(ends, d)
		}
	}
	if len(ends) == 0 {
		return &agentproto.WarrantyFact{State: agentproto.FactUnknown, Tool: tool, Reason: tool + " lists no end date."}
	}
	f := &agentproto.WarrantyFact{State: agentproto.FactRead, Tool: tool, End: slices.Max(ends)}
	if len(starts) > 0 {
		f.Start = slices.Min(starts)
	}
	return f
}

// warrantyDate reads a date as these tools write it (ISO, a CIM datetime,
// compact, or month/day/year), empty when it is none of those.
func warrantyDate(s string) string {
	s = strings.TrimSpace(s)
	day, _, _ := strings.Cut(s, " ")
	for _, c := range []struct{ layout, value string }{
		{"2006-01-02", s[:min(len(s), 10)]},
		{"20060102", s[:min(len(s), 8)]},
		{"1/2/2006", day},
	} {
		if t, err := time.Parse(c.layout, c.value); err == nil && t.Year() >= 1990 {
			return t.Format(time.DateOnly)
		}
	}
	return ""
}
