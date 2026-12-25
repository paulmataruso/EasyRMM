//go:build integration

package app_test

import (
	"bufio"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"
)

// TestSyslogDestinationsAPI manages the list of syslog destinations through
// the console API, sends a test message to a collector (ADR-0023, ADR-0060),
// and has an organization keep a destination of its own, which a private
// address needs a super administrator's approval for.
func TestSyslogDestinationsAPI(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = ln.Close() }()
	got := make(chan string, 4)
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer func() { _ = c.Close() }()
				_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
				line, _ := bufio.NewReader(c).ReadString('}')
				got <- line
			}()
		}
	}()
	port := ln.Addr().(*net.TCPAddr).Port

	type dest struct {
		ID           string `json:"id"`
		Name         string `json:"name"`
		Enabled      bool   `json:"enabled"`
		Transport    string `json:"transport"`
		Host         string `json:"host"`
		Port         int    `json:"port"`
		CarriesAudit bool   `json:"carriesAudit"`
		CarriesLogs  bool   `json:"carriesLogs"`
		LogFacility  int    `json:"logFacility"`
		LogSensitive bool   `json:"logSensitive"`
		Approved     bool   `json:"privateApproved"`
		Hostname     string `json:"hostname"`
		UpdatedBy    string `json:"updatedBy"`
		Status       struct {
			Backlog int64 `json:"backlog"`
		} `json:"status"`
	}
	type list struct {
		Items []dest `json:"items"`
	}
	var l list
	admin.expect(http.StatusOK, "GET", "/api/v1/syslog-destinations", nil, &l)
	if len(l.Items) != 0 {
		t.Fatalf("a new installation's list %+v", l)
	}

	// A test message to an unsaved destination.
	var res struct {
		OK      bool   `json:"ok"`
		Message string `json:"message"`
	}
	in := map[string]any{"name": "SIEM", "enabled": true, "transport": "tcp", "host": "127.0.0.1", "port": port, "facility": 13,
		"carriesAudit": true, "carriesLogs": true, "startFrom": "now"}
	admin.expect(http.StatusOK, "POST", "/api/v1/syslog-destinations/test", in, &res)
	if !res.OK {
		t.Fatalf("test: %+v", res)
	}
	select {
	case m := <-got:
		if !strings.Contains(m, " easyrmm - test [origin software=\"EasyRMM\"") || !strings.Contains(m, `"requestedBy":"admin@msp.example"`) {
			t.Fatalf("test message %q", m)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the collector received no test message")
	}
	wantStatus(t, admin.do("POST", "/api/v1/syslog-destinations/test", map[string]any{"transport": "tcp", "host": "127.0.0.1"}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("POST", "/api/v1/syslog-destinations/test", map[string]any{"bogus": 1}), http.StatusUnprocessableEntity, "validation_failed")

	// Creating, changing, deleting.
	wantStatus(t, admin.do("POST", "/api/v1/syslog-destinations", map[string]any{"name": "x", "transport": "carrier pigeon"}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("POST", "/api/v1/syslog-destinations", []int{1}), http.StatusBadRequest, "")
	// UDP carries the audit log only.
	wantStatus(t, admin.do("POST", "/api/v1/syslog-destinations", map[string]any{"name": "u", "transport": "udp", "host": "siem", "port": 514, "carriesLogs": true}), http.StatusUnprocessableEntity, "validation_failed")
	var d dest
	admin.expect(http.StatusCreated, "POST", "/api/v1/syslog-destinations", in, &d)
	if d.ID == "" || !d.Enabled || d.Transport != "tcp" || d.Port != port || !d.CarriesAudit || !d.CarriesLogs || d.LogFacility != 16 || !d.LogSensitive ||
		d.UpdatedBy != "admin@msp.example" || d.Status.Backlog != 1 {
		t.Fatalf("created %+v", d)
	}
	wantStatus(t, admin.do("POST", "/api/v1/syslog-destinations", in), http.StatusConflict, "name_in_use")
	in["name"] = "SIEM 2"
	in["logSensitive"] = false
	admin.expect(http.StatusOK, "PUT", "/api/v1/syslog-destinations/"+d.ID, in, &d)
	if d.Name != "SIEM 2" || d.LogSensitive {
		t.Fatalf("changed %+v", d)
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/syslog-destinations", nil, &l)
	if len(l.Items) != 1 || l.Items[0].ID != d.ID {
		t.Fatalf("list %+v", l)
	}
	// One destination by its id; an id nobody has, or that is not an id, is not found.
	var one dest
	admin.expect(http.StatusOK, "GET", "/api/v1/syslog-destinations/"+d.ID, nil, &one)
	if one.ID != d.ID || one.Name != "SIEM 2" {
		t.Fatalf("get %+v", one)
	}
	nobody := "00000000-0000-4000-8000-00000000dead"
	wantStatus(t, admin.do("GET", "/api/v1/syslog-destinations/"+nobody, nil), http.StatusNotFound, "")
	wantStatus(t, admin.do("PUT", "/api/v1/syslog-destinations/"+nobody, in), http.StatusNotFound, "")
	wantStatus(t, admin.do("DELETE", "/api/v1/syslog-destinations/"+nobody, nil), http.StatusNotFound, "")
	wantStatus(t, admin.do("POST", "/api/v1/syslog-destinations/"+nobody+"/approve-private", map[string]any{"approved": true}), http.StatusNotFound, "")
	// Its recent deliveries: a list; for an id nobody has, or that is not an id, none.
	var deliveries struct {
		Items []struct {
			Kind string `json:"kind"`
		} `json:"items"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/syslog-destinations/"+d.ID+"/deliveries", nil, &deliveries)
	if deliveries.Items == nil {
		t.Fatal("deliveries: no list")
	}
	wantStatus(t, admin.do("GET", "/api/v1/syslog-destinations/"+nobody+"/deliveries", nil), http.StatusNotFound, "")
	if r := admin.do("GET", "/api/v1/syslog-destinations/not-an-id/deliveries", nil); r.status < 400 || r.status >= 500 {
		t.Fatalf("deliveries of an id that is not one: %d", r.status)
	}
	if r := admin.do("GET", "/api/v1/syslog-destinations/not-an-id", nil); r.status < 400 || r.status >= 500 {
		t.Fatalf("an id that is not one: %d", r.status)
	}
	if r := admin.do("PUT", "/api/v1/syslog-destinations/"+d.ID, "not an object"); r.status < 400 || r.status >= 500 {
		t.Fatalf("a body that is not an object: %d", r.status)
	}

	// Everything is in the audit log.
	var entries struct {
		Items []struct {
			Action string `json:"action"`
		} `json:"items"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/audit?action=syslog_destination", nil, &entries)
	if len(entries.Items) != 3 {
		t.Fatalf("audit %+v", entries.Items)
	}
	// All three were a person's doing: the actor filter keeps or drops them.
	for kind, want := range map[string]int{"user": 3, "agent": 0, "system": 0} {
		admin.expect(http.StatusOK, "GET", "/api/v1/audit?action=syslog_destination&actorType="+kind, nil, &entries)
		if len(entries.Items) != want {
			t.Fatalf("actorType=%s: %+v", kind, entries.Items)
		}
	}
	wantStatus(t, admin.do("GET", "/api/v1/audit?actorType=robot", nil), http.StatusUnprocessableEntity, "")

	// An organization's administrator keeps destinations of its own, for its
	// device logs only; the platform's are not theirs.
	acme := orgID(t, admin, "Acme")
	invite(t, h, admin, "olive@acme.example", []map[string]any{{"role": "org_admin", "organizationId": acme}})
	org := h.client()
	org.signIn("olive@acme.example", "a long and unusual passphrase", "")
	wantStatus(t, org.do("GET", "/api/v1/syslog-destinations", nil), http.StatusForbidden, "forbidden")
	wantStatus(t, org.do("POST", "/api/v1/syslog-destinations/test", in), http.StatusForbidden, "forbidden")
	wantStatus(t, org.do("GET", "/api/v1/syslog-destinations/"+d.ID, nil), http.StatusForbidden, "forbidden")
	base := "/api/v1/organizations/" + acme + "/syslog-destinations"
	var od dest
	// ADR-0053's organization policy: the server's own address and loopback are never an
	// organization's destination, whatever an approval says.
	wantStatus(t, org.do("POST", base, map[string]any{"name": "Loopback", "enabled": true, "transport": "tcp", "host": "127.0.0.1", "port": port}), http.StatusUnprocessableEntity, "")
	own := map[string]any{"name": "Acme SIEM", "enabled": true, "transport": "tcp", "host": "10.77.0.5", "port": port, "carriesAudit": true}
	org.expect(http.StatusCreated, "POST", base, own, &od)
	if od.CarriesAudit || !od.CarriesLogs {
		t.Fatalf("an organization's destination carries the audit log: %+v", od)
	}
	// Its own destination is its own: the platform's is not found there.
	wantStatus(t, org.do("GET", base+"/"+d.ID, nil), http.StatusNotFound, "")
	var own1 dest
	org.expect(http.StatusOK, "GET", base+"/"+od.ID, nil, &own1)
	var ownList list
	org.expect(http.StatusOK, "GET", base, nil, &ownList)
	if own1.ID != od.ID || len(ownList.Items) != 1 || ownList.Items[0].ID != od.ID {
		t.Fatalf("an organization's own list %+v and destination %+v", ownList, own1)
	}
	wantStatus(t, org.do("GET", base+"/"+nobody, nil), http.StatusNotFound, "")
	wantStatus(t, org.do("PUT", base+"/"+nobody, own), http.StatusNotFound, "")
	wantStatus(t, org.do("DELETE", base+"/"+nobody, nil), http.StatusNotFound, "")
	// An organization reads its own destination's deliveries, not the platform's.
	org.expect(http.StatusOK, "GET", base+"/"+od.ID+"/deliveries", nil, &deliveries)
	wantStatus(t, org.do("GET", base+"/"+d.ID+"/deliveries", nil), http.StatusNotFound, "")
	if r := org.do("PUT", base+"/"+od.ID, "not an object"); r.status < 400 || r.status >= 500 {
		t.Fatalf("a body that is not an object: %d", r.status)
	}
	// A private address is not dialed until a super administrator approves it.
	org.expect(http.StatusOK, "POST", base+"/test", map[string]any{"id": od.ID, "transport": "tcp", "host": "10.77.0.5", "port": port, "name": "Acme SIEM"}, &res)
	if res.OK || !strings.Contains(res.Message, "has not approved") {
		t.Fatalf("a private address before approval: %+v", res)
	}
	wantStatus(t, org.do("POST", "/api/v1/syslog-destinations/"+od.ID+"/approve-private", map[string]any{"approved": true}), http.StatusForbidden, "forbidden")
	var waiting list
	admin.expect(http.StatusOK, "GET", "/api/v1/syslog-destinations/organization-owned", nil, &waiting)
	if len(waiting.Items) != 1 || waiting.Items[0].Approved {
		t.Fatalf("waiting for approval %+v", waiting)
	}
	admin.expect(http.StatusOK, "POST", "/api/v1/syslog-destinations/"+od.ID+"/approve-private", map[string]any{"approved": true}, &od)
	if !od.Approved {
		t.Fatalf("approved %+v", od)
	}
	// An approval is taken back the same way, and given again.
	admin.expect(http.StatusOK, "POST", "/api/v1/syslog-destinations/"+od.ID+"/approve-private", map[string]any{"approved": false}, &od)
	if od.Approved {
		t.Fatalf("an approval taken back %+v", od)
	}
	admin.expect(http.StatusOK, "POST", "/api/v1/syslog-destinations/"+od.ID+"/approve-private", map[string]any{"approved": true}, &od)
	// Approved, it is dialed (and nothing answers at that address), not refused by the policy.
	org.expect(http.StatusOK, "POST", base+"/test", map[string]any{"id": od.ID, "transport": "tcp", "host": "10.77.0.5", "port": port, "name": "Acme SIEM"}, &res)
	if strings.Contains(res.Message, "has not approved") {
		t.Fatalf("after approval: %+v", res)
	}
	// Moving it somewhere else takes the approval away.
	own["port"] = port + 1
	org.expect(http.StatusOK, "PUT", base+"/"+od.ID, own, &od)
	if od.Approved {
		t.Fatalf("an approval outlived the address: %+v", od)
	}
	org.expect(http.StatusNoContent, "DELETE", base+"/"+od.ID, nil, nil)
	admin.expect(http.StatusNoContent, "DELETE", "/api/v1/syslog-destinations/"+d.ID, nil, nil)
	wantStatus(t, h.client().do("GET", "/api/v1/syslog-destinations", nil), http.StatusUnauthorized, "")
}
