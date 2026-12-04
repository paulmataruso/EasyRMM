package auditfwd

import (
	"encoding/json"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/logblock"
	"github.com/paulmataruso/easyrmm/server/internal/addrpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
)

func TestLogMessageShapeAndLimits(t *testing.T) {
	org, site, dev := uuid.New(), uuid.New(), uuid.New()
	b := logstore.ForwardBlock{OrganizationID: org, SiteID: site, DeviceID: dev}
	n := names{org: "Acme", site: "HQ", device: "DB-01", host: "db01.acme.test"}
	ev := logblock.Event{Time: time.Date(2026, 12, 3, 9, 0, 0, 0, time.UTC), Source: "windows.security", ID: "4625", Level: "warn", Message: "failed",
		Fields: map[string]string{"user": "bob"}, Sensitive: map[string]string{"cmdline": "x"}}
	f := newFormatter(16, "db01.acme.test", "1.0.0")
	m := string(logMessage(f, b, n, ev, true))
	if !strings.HasPrefix(m, "<132>1 2026-12-03T09:00:00.000000Z db01.acme.test easyrmm - windows.security ") {
		t.Fatalf("header %q", m)
	}
	var body map[string]any
	if err := json.Unmarshal([]byte(m[strings.Index(m, "] ")+2:]), &body); err != nil {
		t.Fatal(err)
	}
	if body["sensitive"] == nil || body["code"] != "4625" || body["organization"].(map[string]any)["id"] != org.String() {
		t.Fatalf("body %v", body)
	}
	if strings.Contains(string(logMessage(f, b, n, ev, false)), "cmdline") {
		t.Fatal("a sensitive field went where none was asked for")
	}
	// A message over 32 KiB is cut to fit and says so.
	ev.Message = strings.Repeat("é", 20_000)
	ev.Fields = map[string]string{"big": strings.Repeat("x", 20_000)}
	long := logMessage(f, b, n, ev, true)
	if len(long) > maxFrame || !strings.Contains(string(long), `"truncated":true`) {
		t.Fatalf("a long event: %d bytes", len(long))
	}
	if cutString("abc", 10) != "abc" || !strings.HasSuffix(cutString("aé", 2), "a") {
		t.Fatal("cutString")
	}
}

func TestLogSeverityAndHelpers(t *testing.T) {
	for level, want := range map[string]int{"error": 3, "warn": 4, "debug": 7, "info": 6, "": 6} {
		if got := logSeverity(level); got != want {
			t.Errorf("%q: %d, want %d", level, got, want)
		}
	}
	if firstNonEmpty("", "b") != "b" || firstNonEmpty("a", "b") != "a" {
		t.Error("firstNonEmpty")
	}
	id := uuid.New()
	if derefID(nil) != uuid.Nil || derefID(&id) != id {
		t.Error("derefID")
	}
	if len(nonNil(nil)) != 0 || len(nonNilIDs(nil)) != 0 || len(orEmpty(nil)) != 0 || len(orEmptyIDs(nil)) != 0 {
		t.Error("empty lists")
	}
}

func TestTheOrganizationPolicyHoldsAnOrganizationsDestinationBack(t *testing.T) {
	s := &Service{}
	strict := s.strict(true, nil)
	for addr, why := range map[string]string{
		"10.0.0.1": "approved", "192.168.1.1": "approved", "100.64.0.9": "approved", "127.0.0.1": "no destination", "::1": "no destination",
		"0.0.0.0": "no destination", "169.254.169.254": "", "8.8.8.8": "ok", "203.0.113.9": "no destination",
	} {
		err := control(strict)("tcp", addr+":514", nil)
		switch why {
		case "ok":
			if err != nil {
				t.Errorf("%s: %v", addr, err)
			}
		case "approved":
			if err == nil || !addrpolicy.NeedsApproval(err) {
				t.Errorf("%s: want the refusal an approval cures, got %v", addr, err)
			}
		default:
			if err == nil {
				t.Errorf("%s was allowed", addr)
			}
		}
	}
	// An approval covers the addresses it names and no others.
	approved := s.strict(true, []string{"10.0.0.1"})
	if err := control(approved)("tcp", "10.0.0.1:514", nil); err != nil {
		t.Errorf("an approved address: %v", err)
	}
	if err := control(approved)("tcp", "10.0.0.2:514", nil); err == nil {
		t.Error("an address next to the approved one")
	}
	// The platform's own destination may be on loopback and private networks, never on metadata.
	if err := control(nil)("tcp", "127.0.0.1:514", nil); err != nil {
		t.Errorf("the platform's own destination on loopback: %v", err)
	}
	if err := control(nil)("tcp", "169.254.169.254:80", nil); err == nil {
		t.Error("cloud metadata was allowed")
	}
	// The server's own addresses, networks and names are the server's.
	env := addrpolicy.NewEnvironment(func() []string { return []string{"rmm.example.com"} }, []netip.Addr{netip.MustParseAddr("198.18.0.0")})
	s.SetEnvironment(env)
	if err := (Destination{Host: "RMM.example.com.", Strict: s.strict(true, nil)}).refusedName(); err == nil {
		t.Error("the deployment's own name")
	}
	if err := (Destination{Host: "siem.example.com", Strict: s.strict(true, nil)}).refusedName(); err != nil {
		t.Errorf("another name: %v", err)
	}
	if err := (Destination{Host: "rmm.example.com"}).refusedName(); err != nil {
		t.Errorf("the platform's: %v", err)
	}
	// At setup: what no approval could allow is refused, what one could is stored.
	org := Owner{Organization: uuid.New()}
	for host, refuse := range map[string]bool{"169.254.169.254": true, "127.0.0.1": true, "10.1.2.3": false, "8.8.8.8": false, "siem.example.com": false} {
		err := s.guardAddress(org, Destination{Host: host}, nil)
		if (err != nil) != refuse {
			t.Errorf("%s: refused is %v, want %v (%v)", host, err != nil, refuse, err)
		}
	}
	if err := s.guardAddress(Owner{}, Destination{Host: "169.254.169.254"}, nil); err != nil {
		t.Errorf("the platform's is judged at dial: %v", err)
	}
	if got, err := resolveApproval("10.1.2.3"); err != nil || len(got) != 1 || got[0] != "10.1.2.3" {
		t.Errorf("an approval of an address covers it: %v %v", got, err)
	}
	if o := (Owner{}); !o.Platform() || o.arg() != nil {
		t.Error("the platform owner")
	}
}

func TestIngestPolicyClasses(t *testing.T) {
	// The forwarder reads what ingest wrote: the forward class is never searched.
	if logstore.DefaultPolicy().Class() != "d30" || (logstore.IngestPolicy{Forward: true}).Class() != logstore.ForwardClass {
		t.Error("classes")
	}
}
