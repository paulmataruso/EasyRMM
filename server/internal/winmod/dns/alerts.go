package dns

import (
	"encoding/json"

	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/rolekit"
)

// The alert kinds of ADR-0076 section 4. dns_zone_deleted and
// dns_forwarders_changed count the DNS Server audit events 513 and 537 of the
// last two hours, read hourly by audit_events (ADR-0076 amendments).
const (
	KindServiceStopped    = "dns_service_stopped"
	KindZoneDeleted       = "dns_zone_deleted"
	KindForwardersChanged = "dns_forwarders_changed"
)

func serviceState(data json.RawMessage) (string, error) {
	var st Status
	if err := json.Unmarshal(data, &st); err != nil {
		return "", monitoring.ErrUnknown
	}
	return st.ServiceState, nil
}

// AlertKinds are the DNS alerts monitoring registers.
func AlertKinds() monitoring.ModuleAlerts {
	return monitoring.ModuleAlerts{
		Module: modules.DNS,
		Kinds: []monitoring.ModuleKind{
			rolekit.ServiceStoppedKind(modules.DNS, KindServiceStopped, "DNS service stopped", "dns.status", serviceState),
			rolekit.EventKind(modules.DNS, KindZoneDeleted, "DNS zone deleted", "dns.audit_events", "DNS zone deletion(s)", "513"),
			rolekit.EventKind(modules.DNS, KindForwardersChanged, "DNS forwarders changed", "dns.audit_events", "DNS forwarder change(s)", "537"),
		},
		Defaults: []monitoring.DefaultPolicy{
			rolekit.ServiceStoppedDefault("service_stopped", "DNS: service stopped", KindServiceStopped, 10, monitoring.SeverityCritical, true),
			rolekit.EventDefault("zone_deleted", "DNS: a zone was deleted", KindZoneDeleted,
				"The DNS Server audit log recorded a zone deletion in the last two hours. Needs the DNS Server audit log on, which is its default.", monitoring.SeverityWarning, true),
			rolekit.EventDefault("forwarders_changed", "DNS: forwarders were changed", KindForwardersChanged,
				"The DNS Server audit log recorded a forwarder change in the last two hours, whoever made it, this console included. Off by default.", monitoring.SeverityWarning, false),
		},
	}
}
