//go:build integration

package tlsdns

import (
	"context"
	"crypto/rand"
	"errors"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/caddyserver/certmagic"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/libdns/libdns"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// dnsHost is a DNS provider that keeps the records it is given and fails as the test says.
type dnsHost struct {
	mu                   sync.Mutex
	appended, deleted    []string // "zone name"
	appendErr, deleteErr error
	built                []string // "provider zone server"
	buildErr             error
	lastCreds            []byte
}

func (d *dnsHost) AppendRecords(_ context.Context, zone string, recs []libdns.Record) ([]libdns.Record, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	for _, r := range recs {
		d.appended = append(d.appended, zone+" "+r.RR().Name)
	}
	return recs, d.appendErr
}

func (d *dnsHost) DeleteRecords(_ context.Context, zone string, recs []libdns.Record) ([]libdns.Record, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	for _, r := range recs {
		d.deleted = append(d.deleted, zone+" "+r.RR().Name)
	}
	return recs, d.deleteErr
}

type dnsEnv struct {
	t     *testing.T
	svc   *Service
	db    *database.DB
	host  *dnsHost
	actor audit.Actor
	now   time.Time
	// resolved is what the resolver answers for any name.
	resolved []netip.Addr
	resolveE error
	sealer   *secrets.Sealer
}

func newDNSEnv(t *testing.T) *dnsEnv {
	t.Helper()
	inst := testdb.New(t)
	key := make([]byte, secrets.KeySize)
	_, _ = rand.Read(key)
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: key})
	if err != nil {
		t.Fatal(err)
	}
	e := &dnsEnv{t: t, db: inst.DB, host: &dnsHost{}, now: time.Date(2026, 12, 1, 10, 0, 0, 0, time.UTC), sealer: sealer,
		actor:    audit.Actor{Type: audit.ActorUser, ID: uuid.New(), Label: "admin@example.com"},
		resolved: []netip.Addr{netip.MustParseAddr("192.0.2.53")}}
	e.svc = New(Deps{DB: inst.DB, Sealer: sealer, Audit: audit.New(inst.DB, nil), Now: func() time.Time { return e.now },
		Resolve: func(context.Context, string) ([]netip.Addr, error) { return e.resolved, e.resolveE },
		NewProvider: func(name, zone, server string, creds []byte) (certmagic.DNSProvider, []string, error) {
			e.host.built = append(e.host.built, name+" "+zone+" "+server)
			e.host.lastCreds = creds
			if e.host.buildErr != nil {
				return nil, nil, e.host.buildErr
			}
			return e.host, []string{server}, nil
		}})
	return e
}

func (e *dnsEnv) count(sql string, args ...any) (n int) {
	e.t.Helper()
	if err := e.db.ReadTx(context.Background(), database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(context.Background(), sql, args...).Scan(&n)
	}); err != nil {
		e.t.Fatal(err)
	}
	return n
}

func rfc(zone string) SaveInput {
	return SaveInput{Provider: ProviderRFC2136, RFC2136: &RFC2136Input{Server: "ns1.example.com", Zone: zone, KeyName: "acme.", KeySecret: "c2VjcmV0LWtleQ==", Algorithm: "hmac-sha256"}}
}

func cf(zone string) SaveInput {
	return SaveInput{Provider: ProviderCloudflare, Cloudflare: &CloudflareInput{Zone: zone, APIToken: "cf-token-123"}}
}

func TestSaveRejectsWhatIsNotACredential(t *testing.T) {
	e := newDNSEnv(t)
	ctx := context.Background()
	mutRFC := func(f func(*RFC2136Input)) SaveInput {
		in := rfc("example.com")
		f(in.RFC2136)
		return in
	}
	for _, tc := range []struct {
		name string
		in   SaveInput
		want error
		pre  func()
	}{
		{"no provider", SaveInput{}, ErrBadProvider, nil},
		{"a provider that is not known", SaveInput{Provider: "route53"}, ErrBadProvider, nil},
		{"rfc2136 with no settings", SaveInput{Provider: ProviderRFC2136}, ErrMissingField, nil},
		{"cloudflare with no settings", SaveInput{Provider: ProviderCloudflare}, ErrMissingField, nil},
		{"a zone with one label", rfc("com"), ErrBadZone, nil},
		{"an empty zone", rfc(""), ErrBadZone, nil},
		{"a zone with an empty label", rfc("a..com"), ErrBadZone, nil},
		{"a cloudflare zone that is not one", cf("com"), ErrBadZone, nil},
		{"no key name", mutRFC(func(r *RFC2136Input) { r.KeyName = "" }), ErrMissingField, nil},
		{"no key secret", mutRFC(func(r *RFC2136Input) { r.KeySecret = "" }), ErrMissingField, nil},
		{"no algorithm", mutRFC(func(r *RFC2136Input) { r.Algorithm = "" }), ErrMissingField, nil},
		{"no server", mutRFC(func(r *RFC2136Input) { r.Server = "" }), ErrMissingField, nil},
		{"an algorithm that is not allowed", mutRFC(func(r *RFC2136Input) { r.Algorithm = "hmac-md5" }), ErrBadAlgorithm, nil},
		{"a cloudflare credential with no token", SaveInput{Provider: ProviderCloudflare, Cloudflare: &CloudflareInput{Zone: "example.com"}}, ErrMissingField, nil},
		{"a server that is the cloud's metadata address", mutRFC(func(r *RFC2136Input) { r.Server = "169.254.169.254" }), ErrCloudMetadata, nil},
		{"a server with a port that is the metadata address", mutRFC(func(r *RFC2136Input) { r.Server = "169.254.169.254:53" }), ErrCloudMetadata, nil},
		{"a name that resolves to the metadata address", rfc("example.com"), ErrCloudMetadata, func() { e.resolved = []netip.Addr{netip.MustParseAddr("::ffff:169.254.169.254")} }},
		{"a name that does not resolve", rfc("example.com"), ErrBadServer, func() { e.resolveE = errors.New("no such host") }},
		{"a name with no addresses", rfc("example.com"), ErrBadServer, func() { e.resolved = nil }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			e.resolved, e.resolveE = []netip.Addr{netip.MustParseAddr("192.0.2.53")}, nil
			if tc.pre != nil {
				tc.pre()
			}
			if _, _, err := e.svc.Save(ctx, e.actor, tc.in); !errors.Is(err, tc.want) {
				t.Errorf("Save: %v, want %v", err, tc.want)
			}
			if _, _, err := e.svc.Replace(ctx, e.actor, uuid.New(), tc.in); !errors.Is(err, tc.want) {
				t.Errorf("Replace: %v, want %v", err, tc.want)
			}
		})
	}
	if n := e.count(`SELECT count(*) FROM tls_dns_credentials`); n != 0 {
		t.Errorf("%d rows were kept", n)
	}
}

func TestCredentialLifecycle(t *testing.T) {
	e := newDNSEnv(t)
	ctx := context.Background()

	// RFC 2136: the server name is resolved once and pinned; the test makes and removes a record; the secret is sealed.
	got, reason, err := e.svc.Save(ctx, e.actor, rfc(" Example.COM. "))
	if err != nil || reason != ReasonOK || !got.TestOK || got.TestedAt == nil || got.Zone != "example.com" || got.ServerAddr != "192.0.2.53:53" {
		t.Fatalf("save: %+v %q %v", got, reason, err)
	}
	if len(e.host.appended) != 1 || e.host.appended[0] != "example.com. _acme-challenge-test" || len(e.host.deleted) != 1 {
		t.Errorf("the test record: appended %v, deleted %v", e.host.appended, e.host.deleted)
	}
	var sealed []byte
	if err := e.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT credentials FROM tls_dns_credentials WHERE id = $1`, got.ID).Scan(&sealed)
	}); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(sealed), "c2VjcmV0LWtleQ==") || strings.Contains(string(sealed), "acme.") {
		t.Fatal("the secret is stored in the clear")
	}
	if _, err := e.svc.unseal(uuid.New(), sealed); err == nil {
		t.Error("a sealed credential opens for another row")
	}
	if plain, err := e.svc.unseal(got.ID, sealed); err != nil || !strings.Contains(string(plain), `"algorithm":"hmac-sha256."`) {
		t.Errorf("unseal: %s %v", plain, err)
	}
	if n := e.count(`SELECT count(*) FROM audit_log WHERE action = 'tls.dns_save' AND details->>'zone' = 'example.com'`); n != 1 {
		t.Errorf("audit rows: %d", n)
	}

	// Cloudflare, with an override domain for the challenge.
	in := cf("example.org")
	in.OverrideDomain = "acme.example.net"
	e.host.appendErr = errors.New("zone not found")
	cfc, reason, err := e.svc.Save(ctx, e.actor, in)
	if err != nil || reason != ReasonZoneNotFound || cfc.TestOK {
		t.Fatalf("cloudflare with a failing test: %+v %q %v", cfc, reason, err)
	}
	if last := e.host.appended[len(e.host.appended)-1]; last != "acme.example.net. _acme-challenge-test" {
		t.Errorf("the test record went to %q", last)
	}
	e.host.appendErr = nil

	// A zone has one credential.
	if _, _, err := e.svc.Save(ctx, e.actor, cf("example.com")); !errors.Is(err, ErrDuplicateZone) {
		t.Errorf("a second credential for a zone: %v", err)
	}
	if _, _, err := e.svc.Replace(ctx, e.actor, cfc.ID, rfc("example.com")); !errors.Is(err, ErrDuplicateZone) {
		t.Errorf("a replacement that takes another's zone: %v", err)
	}
	list, err := e.svc.List(ctx)
	if err != nil || len(list) != 2 || list[0].Zone != "example.com" || list[1].Zone != "example.org" {
		t.Fatalf("list: %+v %v", list, err)
	}

	// Replace changes the zone and the secret, and tests again.
	e.now = e.now.Add(time.Hour)
	rep, reason, err := e.svc.Replace(ctx, e.actor, got.ID, SaveInput{Provider: ProviderCloudflare, Cloudflare: &CloudflareInput{Zone: "example.io", APIToken: "tok"}})
	if err != nil || reason != ReasonOK || rep.Zone != "example.io" || rep.Provider != ProviderCloudflare || !rep.TestedAt.Equal(e.now) {
		t.Fatalf("replace: %+v %q %v", rep, reason, err)
	}
	if _, _, err := e.svc.Replace(ctx, e.actor, uuid.New(), cf("example.dev")); !errors.Is(err, ErrNotFound) {
		t.Errorf("replacing one that is not there: %v", err)
	}

	// Retest.
	e.host.appendErr = errors.New("dial udp: connection refused")
	if r, err := e.svc.Retest(ctx, e.actor, rep.ID); err != nil || r != ReasonRefused {
		t.Errorf("retest: %q %v", r, err)
	}
	if n := e.count(`SELECT count(*) FROM tls_dns_credentials WHERE id = $1 AND NOT test_ok`, rep.ID); n != 1 {
		t.Error("a failed retest left the credential marked as working")
	}
	e.host.appendErr = nil
	if r, err := e.svc.Retest(ctx, e.actor, rep.ID); err != nil || r != ReasonOK {
		t.Errorf("retest: %q %v", r, err)
	}
	if _, err := e.svc.Retest(ctx, e.actor, uuid.New()); !errors.Is(err, ErrNotFound) {
		t.Errorf("retesting one that is not there: %v", err)
	}
	// A credential this server cannot open.
	if err := e.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE tls_dns_credentials SET credentials = '\x00'::bytea WHERE id = $1`, rep.ID)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := e.svc.Retest(ctx, e.actor, rep.ID); err == nil || !strings.Contains(err.Error(), "unsealing") {
		t.Errorf("retest of a credential that does not open: %v", err)
	}
	// A provider that cannot be built is reported as unknown, not as a failure of the page.
	e.host.buildErr = errors.New("bad credentials")
	if _, reason, err := e.svc.Save(ctx, e.actor, cf("example.dev")); err != nil || reason != ReasonUnknown {
		t.Errorf("a provider that does not build: %q %v", reason, err)
	}
	e.host.buildErr = nil

	// A removal of the test record that fails does not fail the save.
	e.host.deleteErr = errors.New("delete failed")
	if _, reason, err := e.svc.Save(ctx, e.actor, cf("example.app")); err != nil || reason != ReasonOK {
		t.Errorf("a test record that is left behind: %q %v", reason, err)
	}
	e.host.deleteErr = nil

	// Removal.
	if err := e.svc.Remove(ctx, e.actor, rep.ID); err != nil {
		t.Fatal(err)
	}
	if err := e.svc.Remove(ctx, e.actor, rep.ID); !errors.Is(err, ErrNotFound) {
		t.Errorf("removing twice: %v", err)
	}
	if n := e.count(`SELECT count(*) FROM audit_log WHERE action IN ('tls.dns_replace', 'tls.dns_test', 'tls.dns_remove')`); n != 4 {
		t.Errorf("audit rows: %d", n)
	}
}

func TestSolverFollowsTheZone(t *testing.T) {
	e := newDNSEnv(t)
	ctx := context.Background()
	if _, _, err := e.svc.Save(ctx, e.actor, rfc("example.com")); err != nil {
		t.Fatal(err)
	}
	in := cf("example.org")
	in.OverrideDomain = "acme.example.net"
	if _, _, err := e.svc.Save(ctx, e.actor, in); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name     string
		solves   bool
		override string
	}{
		{"example.com", true, ""},
		{"EXAMPLE.com.", true, ""},
		{"rmm.example.com", true, ""},
		{"a.b.rmm.example.com", true, ""},
		{"rmm.example.org", true, "acme.example.net"},
		{"example.net", false, ""},
		{"com", false, ""},
		{"notexample.com", false, ""},
	} {
		s, err := e.svc.SolverFor(ctx, tc.name)
		if err != nil || (s != nil) != tc.solves {
			t.Errorf("%s: %v %v", tc.name, s, err)
			continue
		}
		if s != nil && (s.OverrideDomain != tc.override || s.DNSManager.DNSProvider == nil || s.DNSManager.TTL != time.Minute || len(s.DNSManager.Resolvers) != 1 && tc.override == "") {
			t.Errorf("%s: solver %+v", tc.name, s)
		}
	}
	// A credential that does not open, and one whose provider does not build, are errors, not silence.
	e.host.buildErr = errors.New("no provider")
	if _, err := e.svc.SolverFor(ctx, "example.com"); err == nil {
		t.Error("a provider that does not build")
	}
	e.host.buildErr = nil
	if err := e.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE tls_dns_credentials SET credentials = '\x00'::bytea WHERE zone = 'example.com'`)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := e.svc.SolverFor(ctx, "example.com"); err == nil || !strings.Contains(err.Error(), "unsealing") {
		t.Errorf("a credential that does not open: %v", err)
	}
}
