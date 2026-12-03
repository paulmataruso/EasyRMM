package auditfwd

import (
	"encoding/json"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/logblock"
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

func TestPrivateAddressesAreRefusedForAnOrganizationsDestination(t *testing.T) {
	for addr, private := range map[string]bool{"10.0.0.1": true, "127.0.0.1": true, "192.168.1.1": true, "::1": true, "0.0.0.0": true, "8.8.8.8": false, "203.0.113.9": false} {
		if privateAddr(netip.MustParseAddr(addr)) != private {
			t.Errorf("%s: private is %v", addr, !private)
		}
	}
	if err := control(false)("tcp", "127.0.0.1:514", nil); err != nil {
		t.Errorf("the platform's own destination on loopback: %v", err)
	}
	if err := control(true)("tcp", "127.0.0.1:514", nil); err == nil || !strings.Contains(err.Error(), "private address") {
		t.Errorf("an organization's on loopback: %v", err)
	}
	if err := control(true)("tcp", "8.8.8.8:514", nil); err != nil {
		t.Errorf("a public address: %v", err)
	}
	if err := control(false)("tcp", "169.254.169.254:80", nil); err == nil {
		t.Error("cloud metadata was allowed")
	}
	s := &Service{}
	if err := s.guardAddress(Owner{Organization: uuid.New()}, Destination{Host: "169.254.169.254"}, false); err == nil {
		t.Error("an organization's destination on the metadata address")
	}
	if err := s.guardAddress(Owner{}, Destination{Host: "169.254.169.254"}, false); err != nil {
		t.Errorf("the platform's is judged at dial: %v", err)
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
