package redfish

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// The fixtures are DMTF's public-rackmount1 mockup (BSD-3-Clause, see
// THIRD_PARTY_NOTICES.md). The small collection documents that tie them together
// (the system's log service list, the chassis' links) are written here in the
// same shape, because the mockup keeps those in files this test does not need.

func fx(t *testing.T, name string) []byte {
	t.Helper()
	b, err := os.ReadFile("../hardware/testdata/redfish/" + name)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

type controller struct {
	t        *testing.T
	mu       sync.Mutex
	requests []string
	deleted  bool
	noSess   bool
	subsys   bool
}

func (c *controller) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	c.mu.Lock()
	c.requests = append(c.requests, r.Method+" "+r.URL.RequestURI())
	c.mu.Unlock()
	w.Header().Set("Content-Type", "application/json")
	p := r.URL.Path
	write := func(b []byte) { _, _ = w.Write(b) }
	switch {
	case r.Method == http.MethodPost && p == "/redfish/v1/SessionService/Sessions":
		if c.noSess {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		w.Header().Set("X-Auth-Token", "tok123")
		w.Header().Set("Location", "/redfish/v1/SessionService/Sessions/77")
		w.WriteHeader(http.StatusCreated)
	case r.Method == http.MethodDelete:
		c.deleted = r.Header.Get("X-Auth-Token") == "tok123"
	case r.Method != http.MethodGet:
		w.WriteHeader(http.StatusMethodNotAllowed)
	case c.noSess && r.Header.Get("Authorization") == "":
		w.WriteHeader(http.StatusUnauthorized)
	case !c.noSess && r.Header.Get("X-Auth-Token") != "tok123":
		w.WriteHeader(http.StatusUnauthorized)
	case p == "/redfish/v1/Systems":
		write([]byte(`{"Members":[{"@odata.id":"/redfish/v1/Systems/437XR1138R2"}]}`))
	case p == "/redfish/v1/Systems/437XR1138R2":
		// The rackmount mockup's system, with the links the localstorage mockup's system has.
		var sys map[string]any
		if err := json.Unmarshal(fx(c.t, "system.json"), &sys); err != nil {
			c.t.Fatal(err)
		}
		sys["Storage"] = map[string]string{"@odata.id": "/redfish/v1/Systems/437XR1138R2/Storage"}
		sys["Memory"] = map[string]string{"@odata.id": "/redfish/v1/Systems/437XR1138R2/Memory"}
		b, _ := json.Marshal(sys)
		write(b)
	case p == "/redfish/v1/Systems/437XR1138R2/Storage":
		write(fx(c.t, "storage_collection.json"))
	case p == "/redfish/v1/Systems/437XR1138R2/Storage/1":
		write(fx(c.t, "storage_1.json"))
	case p == "/redfish/v1/Systems/437XR1138R2/Storage/1/Volumes":
		write(fx(c.t, "volumes.json"))
	case p == "/redfish/v1/Systems/437XR1138R2/Storage/1/Volumes/1":
		write(fx(c.t, "volume_1.json"))
	case p == "/redfish/v1/Chassis/1U/Drives/35D38F11ACEF7BD3":
		write(fx(c.t, "drive_1.json"))
	case p == "/redfish/v1/Systems/437XR1138R2/Memory":
		write(fx(c.t, "memory_collection.json"))
	case p == "/redfish/v1/Systems/437XR1138R2/Memory/DIMM1":
		write(fx(c.t, "memory_dimm1.json"))
	case p == "/redfish/v1/Chassis/1U/PowerSubsystem/Batteries":
		write(fx(c.t, "batteries.json"))
	case p == "/redfish/v1/Chassis/1U/PowerSubsystem/Batteries/Module1":
		write(fx(c.t, "battery_1.json"))
	case p == "/redfish/v1/Systems/437XR1138R2/LogServices":
		write([]byte(`{"Members":[{"@odata.id":"/redfish/v1/Systems/437XR1138R2/LogServices/Log1"}]}`))
	case p == "/redfish/v1/Systems/437XR1138R2/LogServices/Log1":
		write([]byte(`{"Entries":{"@odata.id":"/redfish/v1/Systems/437XR1138R2/LogServices/Log1/Entries"}}`))
	case p == "/redfish/v1/Systems/437XR1138R2/LogServices/Log1/Entries" && r.URL.RawQuery != "":
		write([]byte(`{"Members":[]}`))
	case p == "/redfish/v1/Systems/437XR1138R2/LogServices/Log1/Entries":
		write(fx(c.t, "sel_entries.json"))
	case p == "/redfish/v1/Chassis":
		write([]byte(`{"Members":[{"@odata.id":"/redfish/v1/Chassis/1U"}]}`))
	case p == "/redfish/v1/Chassis/1U" && !c.subsys:
		write([]byte(`{"Thermal":{"@odata.id":"/redfish/v1/Chassis/1U/Thermal"},"Power":{"@odata.id":"/redfish/v1/Chassis/1U/Power"}}`))
	case p == "/redfish/v1/Chassis/1U":
		write([]byte(`{"ThermalSubsystem":{"@odata.id":"/redfish/v1/Chassis/1U/ThermalSubsystem"},"PowerSubsystem":{"@odata.id":"/redfish/v1/Chassis/1U/PowerSubsystem"}}`))
	case p == "/redfish/v1/Chassis/1U/Thermal":
		write(fx(c.t, "thermal.json"))
	case p == "/redfish/v1/Chassis/1U/Power":
		write(fx(c.t, "power.json"))
	case p == "/redfish/v1/Chassis/1U/ThermalSubsystem":
		write([]byte(`{"Fans":{"@odata.id":"/redfish/v1/Chassis/1U/ThermalSubsystem/Fans"}}`))
	case p == "/redfish/v1/Chassis/1U/ThermalSubsystem/Fans":
		write([]byte(`{"Members":[{"@odata.id":"/redfish/v1/Chassis/1U/ThermalSubsystem/Fans/CPU1"}]}`))
	case p == "/redfish/v1/Chassis/1U/ThermalSubsystem/Fans/CPU1":
		write(fx(c.t, "fan_cpu1.json"))
	case p == "/redfish/v1/Chassis/1U/PowerSubsystem":
		write([]byte(`{"PowerSupplies":{"@odata.id":"/redfish/v1/Chassis/1U/PowerSubsystem/PowerSupplies"},"Batteries":{"@odata.id":"/redfish/v1/Chassis/1U/PowerSubsystem/Batteries"}}`))
	case p == "/redfish/v1/Chassis/1U/PowerSubsystem/PowerSupplies":
		write([]byte(`{"Members":[{"@odata.id":"/redfish/v1/Chassis/1U/PowerSubsystem/PowerSupplies/Bay1"}]}`))
	case p == "/redfish/v1/Chassis/1U/PowerSubsystem/PowerSupplies/Bay1":
		write(fx(c.t, "psu_bay1.json"))
	default:
		w.WriteHeader(http.StatusNotFound)
	}
}

func start(t *testing.T, c *controller) (*Client, string) {
	t.Helper()
	c.t = t
	srv := httptest.NewTLSServer(c)
	t.Cleanup(srv.Close)
	sum := sha256.Sum256(srv.Certificate().Raw)
	return &Client{Base: srv.URL, Username: "reader", Password: "pw"}, hex.EncodeToString(sum[:])
}

func TestReadThroughASession(t *testing.T) {
	c := &controller{}
	cl, fp := start(t, c)
	rep := cl.Read(context.Background())
	if rep.State != agentproto.FactRead || rep.Fingerprint != fp {
		t.Fatalf("%+v (fingerprint %s)", rep.Section, fp)
	}
	if rep.Model != "3500" || rep.PowerState != "On" || rep.Health != "Warning" {
		t.Errorf("system: %q %q %q", rep.Model, rep.PowerState, rep.Health)
	}
	var temp, fans int
	for _, s := range rep.Sensors {
		switch s.Kind {
		case agentproto.SensorTemperature:
			temp++
		case agentproto.SensorFan:
			fans++
		}
	}
	if temp == 0 || fans == 0 {
		t.Errorf("sensors: %d temperatures, %d fans", temp, fans)
	}
	// CPU1 Temp: 41 °C, 42 non-critical, 45 critical; CPU2's sensor is disabled and not listed.
	if s := rep.Sensors[0]; s.Name != "CPU1 Temp" || *s.Value.Value != 41 || *s.High.Value != 42 || *s.Critical.Value != 45 {
		t.Errorf("first sensor %+v", s)
	}
	for _, s := range rep.Sensors {
		if s.Name == "CPU2 Temp" {
			t.Error("a disabled sensor was listed")
		}
	}
	if len(rep.Supplies) == 0 || rep.Supplies[0].Status != agentproto.SupplyNonCrit || rep.Supplies[0].MaxWatts != 800 || rep.Supplies[0].Source != agentproto.SourceRedfish {
		t.Errorf("supplies %+v", rep.Supplies)
	}
	if len(rep.Events) != 2 || rep.Events[0].ID != "1" || rep.Events[0].Severity != "Critical" || rep.Events[0].Created.Year() != 2012 {
		t.Errorf("events %+v", rep.Events)
	}
	// Storage and memory (the localstorage mockup) and the battery (rackmount1's).
	kinds := map[string]agentproto.RedfishPart{}
	for _, p := range rep.Parts {
		kinds[p.Kind+"/"+p.ID] = p
	}
	if p := kinds["controller/1/0"]; p.Name != "Contoso Integrated RAID" || p.Health != "OK" || p.Model != "12Gbs Integrated RAID" {
		t.Errorf("controller %+v of %+v", p, rep.Parts)
	}
	if p := kinds["volume/1"]; p.Detail != "RAID1" || p.CapacityBytes != 899527000064 || p.Health != "OK" {
		t.Errorf("volume %+v", p)
	}
	if p := kinds["drive/35D38F11ACEF7BD3"]; p.Model != "C123" || p.FailurePredicted || p.CapacityBytes != 899527000064 {
		t.Errorf("drive %+v", p)
	}
	if p := kinds["memory/DIMM1"]; p.Detail != "MultiBitECC" || p.CapacityBytes != 32768<<20 {
		t.Errorf("memory %+v", p)
	}
	if !c.deleted {
		t.Error("the session was not deleted")
	}
	// Reads only: GET, and the session's POST and DELETE.
	for _, r := range c.requests {
		if !strings.HasPrefix(r, "GET /redfish/v1") && r != "POST /redfish/v1/SessionService/Sessions" && r != "DELETE /redfish/v1/SessionService/Sessions/77" {
			t.Errorf("request %s", r)
		}
	}
}

func TestReadFallsBackToBasicAndSubsystems(t *testing.T) {
	c := &controller{noSess: true, subsys: true}
	cl, _ := start(t, c)
	rep := cl.Read(context.Background())
	if rep.State != agentproto.FactRead {
		t.Fatalf("%+v", rep.Section)
	}
	if len(rep.Sensors) != 1 || rep.Sensors[0].Kind != agentproto.SensorFan || len(rep.Supplies) != 1 {
		t.Errorf("sensors %+v supplies %+v", rep.Sensors, rep.Supplies)
	}
	// The battery (rackmount1's PowerSubsystem), found through the subsystem.
	var bat *agentproto.RedfishPart
	for i := range rep.Parts {
		if rep.Parts[i].Kind == agentproto.PartBattery {
			bat = &rep.Parts[i]
		}
	}
	if bat == nil || bat.ID != "Module1" || bat.Health != "OK" || bat.LifeLeftPercent == nil || *bat.LifeLeftPercent != 91 {
		t.Errorf("battery %+v of %+v", bat, rep.Parts)
	}
}

func TestReadChecksThePin(t *testing.T) {
	c := &controller{}
	cl, fp := start(t, c)
	cl.Pin = strings.ToUpper(fp)
	if rep := cl.Read(context.Background()); rep.State != agentproto.FactRead {
		t.Errorf("the pinned certificate: %+v", rep.Section)
	}
	c2 := &controller{}
	cl2, _ := start(t, c2)
	cl2.Pin = strings.Repeat("0", 64)
	rep := cl2.Read(context.Background())
	if rep.State != agentproto.FactUnknown || rep.Reason != agentproto.ReasonBadChecksum || len(c2.requests) != 0 {
		t.Errorf("another certificate: %+v, %d requests", rep.Section, len(c2.requests))
	}
}

func TestReadRefusedAccount(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusUnauthorized) }))
	defer srv.Close()
	rep := (&Client{Base: srv.URL, Username: "x", Password: "y"}).Read(context.Background())
	if rep.State != agentproto.FactUnknown || rep.Reason != agentproto.ReasonAccessDenied {
		t.Errorf("%+v", rep.Section)
	}
	rep = (&Client{Base: "http://insecure", Username: "x"}).Read(context.Background())
	if rep.State != agentproto.FactUnknown {
		t.Errorf("a plain http address: %+v", rep.Section)
	}
}

func TestOnlyReadablePathsAreAsked(t *testing.T) {
	cl := &Client{Base: "https://127.0.0.1:1"}
	for _, p := range []string{"/redfish/v1/Systems?$filter=x", "/other", "/redfish/v1/../x", "/redfish/v1/Systems/a b", "http://evil/redfish/v1", "/redfish/v1/Actions/ComputerSystem.Reset?x=1"} {
		if _, err := cl.get(context.Background(), p); err == nil || !strings.Contains(err.Error(), "refusing") {
			t.Errorf("%q: %v", p, err)
		}
	}
	for _, p := range []string{"/redfish/v1", "/redfish/v1/", "/redfish/v1/Systems/437XR1138R2/LogServices/Log1/Entries?$skiptoken=2", "/redfish/v1/Chassis/1U/Thermal#/Fans/0"} {
		if !readable.MatchString(p) {
			t.Errorf("%q refused", p)
		}
	}
}

func TestParsersRefuseGarbageAndKeepNoGuess(t *testing.T) {
	for _, f := range []func([]byte) error{
		func(b []byte) error { _, err := ParseSystem(b); return err },
		func(b []byte) error { _, err := ParseThermal(b); return err },
		func(b []byte) error { _, err := ParsePower(b); return err },
		func(b []byte) error { _, _, err := ParseEntries(b); return err },
		func(b []byte) error { _, err := Members(b); return err },
		func(b []byte) error { _, err := ParsePowerSupply(b); return err },
		func(b []byte) error { _, _, err := ParseFan(b); return err },
	} {
		if err := f([]byte("<html>")); err == nil {
			t.Error("garbage accepted")
		}
	}
	// A supply with no health is unknown, not OK; an absent bay is not present; a fan in percent has no RPM.
	if p, _ := ParsePowerSupply([]byte(`{"Name":"x","Status":{"State":"Enabled"}}`)); p.Status != agentproto.SupplyUnknown {
		t.Errorf("%+v", p)
	}
	if p, _ := ParsePowerSupply([]byte(`{"Name":"x","Status":{"State":"Absent"}}`)); p.Status != agentproto.SupplyNotPresent {
		t.Errorf("%+v", p)
	}
	if p, _ := ParsePowerSupply([]byte(`{"Name":"x","Status":{"Health":"Critical"}}`)); p.Status != agentproto.SupplyCritical {
		t.Errorf("%+v", p)
	}
	s, ok, _ := ParseFan([]byte(`{"Name":"f","Reading":50,"ReadingUnits":"Percent","Status":{"Health":"Critical"}}`))
	if !ok || s.Value.State == agentproto.FactRead || !s.Fault {
		t.Errorf("%+v", s)
	}
	if ev, next, _ := ParseEntries([]byte(`{"Members":[{"Id":"","Created":"2026-01-01T00:00:00Z"},{"Id":"5","Created":"not a time"},{"Id":"6","Created":"2026-01-01T00:00:00+02:00","Severity":"OK"}],"Members@odata.nextLink":"/redfish/v1/x"}`)); len(ev) != 1 || ev[0].ID != "6" || ev[0].Created.Hour() != 22 || next != "/redfish/v1/x" {
		t.Errorf("%+v %q", ev, next)
	}
	if !errors.Is(ErrPin, ErrPin) {
		t.Fatal()
	}
}
