package inventory

import (
	"errors"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestReadWarranty(t *testing.T) {
	rows := func(r ...map[string]string) wmiQuery {
		return func(string, string, []string) ([]map[string]string, error) { return r, nil }
	}
	missing := func(string, string, []string) ([]map[string]string, error) { return nil, errors.New("no namespace") }
	sys := func(m string) agentproto.SystemInfo { return agentproto.SystemInfo{Manufacturer: m} }

	got := readWarranty(sys("LENOVO"), rows(
		map[string]string{"StartDate": "2022-01-10T00:00:00", "EndDate": "2023-01-09"},
		map[string]string{"StartDate": "2023-01-10", "EndDate": "20260109000000.000000+000"}))
	if got == nil || got.State != agentproto.FactRead || got.Start != "2022-01-10" || got.End != "2026-01-09" {
		t.Errorf("lenovo: %+v", got)
	}
	got = readWarranty(sys("Dell Inc."), rows(map[string]string{"WarrantyEndDate": "3/4/2027 12:00:00 AM"}))
	if got == nil || got.End != "2027-03-04" || got.Tool != agentproto.WarrantyToolDell {
		t.Errorf("dell: %+v", got)
	}
	if got = readWarranty(sys("Dell Inc."), missing); got == nil || got.State != agentproto.FactUnavailable || got.Reason == "" {
		t.Errorf("dell without the tool: %+v", got)
	}
	if got = readWarranty(sys("Lenovo"), rows(map[string]string{"EndDate": "soon"})); got == nil || got.State != agentproto.FactUnknown {
		t.Errorf("unreadable date: %+v", got)
	}
	if got = readWarranty(sys("HP"), rows(map[string]string{"Value": "20240305"})); got == nil || got.ShipDate != "2024-03-05" || got.State != "" {
		t.Errorf("hp: %+v", got)
	}
	if got = readWarranty(sys("HP"), missing); got != nil {
		t.Errorf("hp without the setting: %+v", got)
	}
	if got = readWarranty(sys("Supermicro"), missing); got != nil {
		t.Errorf("another maker: %+v", got)
	}
	if got = readWarranty(agentproto.SystemInfo{Manufacturer: "Dell", Virtualization: "kvm"}, missing); got != nil {
		t.Errorf("a virtual machine: %+v", got)
	}
}
