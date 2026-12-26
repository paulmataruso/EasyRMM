//go:build integration

package app_test

import (
	"context"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

type foundItem struct {
	Kind, ID, Name, Detail, OrganizationName, SiteName string
}

type foundResult struct {
	Groups []struct {
		Kind   string      `json:"kind"`
		Items  []foundItem `json:"items"`
		More   int         `json:"more"`
		Capped bool        `json:"capped"`
	} `json:"groups"`
	Organization *struct{ ID, Name string } `json:"organization"`
}

// names are "kind:name" of every item, sorted.
func (f foundResult) names() []string {
	out := []string{}
	for _, g := range f.Groups {
		for _, i := range g.Items {
			out = append(out, g.Kind+":"+i.Name)
		}
	}
	slices.Sort(out)
	return out
}

func searchAll(c *client, query string) (foundResult, string) {
	var f foundResult
	r := c.expect(http.StatusOK, "GET", "/api/v1/search/all?"+query, nil, &f)
	return f, string(r.body)
}

func row(t *testing.T, h *harness, sql string, args ...any) string {
	t.Helper()
	var id string
	err := h.db.DB.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(context.Background(), sql, args...).Scan(&id)
	})
	if err != nil {
		t.Fatalf("%s: %v", sql, err)
	}
	return id
}

// TestUniversalSearchAPI plants a record of every kind, named "zorble", at
// two sites of one organization and in a second one, and reads them as people
// with different reach (ADR-0141). Secrets planted beside them are neither
// matched nor returned.
func TestUniversalSearchAPI(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	var hq, branch, globex, gsite idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "zorble HQ"}, &hq)
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "zorble Branch"}, &branch)
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations", map[string]string{"name": "zorble Globex"}, &globex)
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+globex.ID+"/sites", map[string]string{"name": "zorble Plant"}, &gsite)

	devices := map[string]string{}
	for _, p := range []struct{ tag, org, site string }{{"hq", acme, hq.ID}, {"branch", acme, branch.ID}, {"globex", globex.ID, gsite.ID}} {
		dev := row(t, h, `INSERT INTO devices (organization_id, site_id, name, hostname) VALUES ($1, $2, 'zorble-pc-'||$3, 'host-'||$3) RETURNING id::text`, p.org, p.site, p.tag)
		devices[p.tag] = dev
		exec(t, h, `INSERT INTO device_inventory (device_id, hash, data) VALUES ($1, repeat('a', 64),
			jsonb_build_object('system', jsonb_build_object('serial', 'SN-'||$2::text||'-7781'),
				'interfaces', jsonb_build_array(jsonb_build_object('name', 'eth0', 'addresses', jsonb_build_array('10.77.'||length($2::text)||'.5/24')))))`, dev, p.tag)
		row(t, h, `INSERT INTO device_groups (organization_id, site_id, name) VALUES ($1, $2, 'zorble group '||$3) RETURNING id::text`, p.org, p.site, p.tag)
		admin.expect(http.StatusCreated, "POST", "/api/v1/scripts", map[string]any{"organizationId": p.org, "siteId": p.site, "name": "zorble script " + p.tag,
			"description": "tidy", "shell": "bash", "body": "echo PLANTEDBODY", "timeoutSeconds": 60}, nil)
		job := row(t, h, `INSERT INTO jobs (id, script_name, shell, body, body_sha256, args, timeout_seconds, expires_at)
			VALUES (gen_random_uuid(), 'zorble job '||$1, 'bash', 'echo PLANTEDJOB', sha256('x'), ARRAY['PLANTEDARG'], 60, now() + interval '1 hour') RETURNING id::text`, p.tag)
		exec(t, h, `INSERT INTO job_runs (job_id, organization_id, site_id, device_id, expires_at, stdout, output_stored_at)
			VALUES ($1, $2, $3, $4, now() + interval '1 hour', 'PLANTEDOUTPUT', now())`, job, p.org, p.site, dev)
		exec(t, h, `INSERT INTO alerts (device_id, name, kind, minutes, severity, value, last_value) VALUES ($1, 'zorble alert '||$2, 'cpu', 5, 'warning', 1, 1)`, dev, p.tag)
		exec(t, h, `INSERT INTO contacts (organization_id, site_id, name, note) VALUES ($1, $2, 'zorble contact '||$3, 'PLANTEDNOTE')`, p.org, p.site, p.tag)
		exec(t, h, `INSERT INTO assets (organization_id, site_id, name, notes) VALUES ($1, $2, 'zorble asset '||$3, 'PLANTEDASSETNOTE')`, p.org, p.site, p.tag)
		exec(t, h, `INSERT INTO credentials (organization_id, site_id, name, kind, username, url, notes)
			VALUES ($1, $2, 'zorble login '||$3, 'login', 'wombat-'||$3, 'https://PLANTEDURL.example', 'PLANTEDCREDNOTE')`, p.org, p.site, p.tag)
		exec(t, h, `INSERT INTO credential_references (organization_id, site_id, name, manager, item_name, notes)
			VALUES ($1, $2, 'zorble vault '||$3, 'bitwarden', 'PLANTEDITEM', 'PLANTEDREFNOTE')`, p.org, p.site, p.tag)
		admin.expect(http.StatusCreated, "POST", "/api/v1/pages?subject=site:"+p.site, map[string]any{"title": "zorble page " + p.tag,
			"body": "uplink\npassword: PLANTEDPASSWORD9", "acknowledgeSecrets": true}, nil)
	}
	admin.expect(http.StatusCreated, "POST", "/api/v1/custom-fields", map[string]any{"subject": "site", "label": "Code word", "key": "code", "type": "text"}, nil)
	admin.expect(http.StatusOK, "PATCH", "/api/v1/sites/"+hq.ID, map[string]any{"customFields": map[string]any{"code": "zorble field hq"}}, nil)
	admin.expect(http.StatusOK, "PATCH", "/api/v1/sites/"+branch.ID, map[string]any{"customFields": map[string]any{"code": "zorble field branch"}}, nil)

	invite(t, h, admin, "zorble-tech@acme.example", []map[string]any{{"role": "technician", "organizationId": acme, "siteId": hq.ID}})
	invite(t, h, admin, "zorble-boss@acme.example", []map[string]any{{"role": "org_admin", "organizationId": acme}})
	invite(t, h, admin, "reader@acme.example", []map[string]any{{"role": "read_only", "organizationId": acme}})
	invite(t, h, admin, "zorble-other@globex.example", []map[string]any{{"role": "org_admin", "organizationId": globex.ID}})
	signIn := func(email string) *client {
		c := h.client()
		c.signIn(email, "a long and unusual passphrase", "")
		return c
	}

	// The administrator finds every kind, from all three sites.
	all, _ := searchAll(admin, "q=zorble")
	kinds := []string{}
	for _, g := range all.Groups {
		kinds = append(kinds, g.Kind)
	}
	want := []string{"device", "organization", "site", "group", "script", "job", "alert", "page", "credential", "reference", "contact", "asset", "field", "user"}
	if !slices.Equal(kinds, want) {
		t.Fatalf("kinds %v, want %v\n%v", kinds, want, all.names())
	}
	for _, g := range all.Groups {
		if g.Kind == "device" && (len(g.Items) != 3 || g.Items[0].SiteName == "" || g.Items[0].OrganizationName == "") {
			t.Fatalf("devices %+v", g.Items)
		}
	}

	// A technician limited to HQ sees nothing of the Branch site or Globex.
	tech := signIn("zorble-tech@acme.example")
	got, _ := searchAll(tech, "q=zorble")
	names := got.names()
	for _, n := range names {
		l := strings.ToLower(n)
		if strings.Contains(l, "branch") || strings.Contains(l, "globex") || strings.Contains(l, "plant") || strings.Contains(l, "other") {
			t.Errorf("the HQ technician sees %q", n)
		}
	}
	for _, n := range []string{"device:zorble-pc-hq", "site:zorble HQ", "group:zorble group hq", "script:zorble script hq", "job:zorble job hq",
		"alert:zorble alert hq", "page:zorble page hq", "credential:zorble login hq", "reference:zorble vault hq", "contact:zorble contact hq",
		"asset:zorble asset hq", "field:Code word"} {
		if !slices.Contains(names, n) {
			t.Errorf("the HQ technician does not see %q: %v", n, names)
		}
	}
	// Serial numbers and addresses find only the devices the person sees.
	for q, device := range map[string]string{"SN-hq-7781": "device:zorble-pc-hq", "10.77.2.5": "device:zorble-pc-hq", "SN-branch": "", "10.77.6.5": ""} {
		f, _ := searchAll(tech, "q="+url.QueryEscape(q))
		found := f.names()
		if (device == "" && len(found) != 0) || (device != "" && !slices.Equal(found, []string{device})) {
			t.Errorf("the technician's %q finds %v", q, found)
		}
	}

	// The other organization's administrator sees only Globex.
	other, _ := searchAll(signIn("zorble-other@globex.example"), "q=zorble")
	for _, n := range other.names() {
		if strings.HasSuffix(n, " hq") || strings.HasSuffix(n, " branch") || strings.HasSuffix(n, "HQ") {
			t.Errorf("Globex's administrator sees %q", n)
		}
	}

	// A user name is matched only for those who may read it.
	reader := signIn("reader@acme.example")
	if f, _ := searchAll(reader, "q=wombat"); len(f.Groups) != 0 {
		t.Errorf("a reader without doc.credential_reveal finds %v", f.names())
	}
	if f, body := searchAll(reader, "q=zorble+login"); len(f.names()) != 2 || strings.Contains(body, "wombat") {
		t.Errorf("a reader's credentials by name: %s", body)
	}
	if f, _ := searchAll(tech, "q=wombat"); !slices.Equal(f.names(), []string{"credential:zorble login hq"}) {
		t.Errorf("the technician's user name search finds %v", f.names())
	}

	// Secrets are neither matched nor returned.
	for _, secret := range []string{"PLANTEDBODY", "PLANTEDJOB", "PLANTEDARG", "PLANTEDOUTPUT", "PLANTEDNOTE", "PLANTEDASSETNOTE",
		"PLANTEDURL", "PLANTEDCREDNOTE", "PLANTEDITEM", "PLANTEDREFNOTE", "PLANTEDPASSWORD9", "a long and unusual", "argon2"} {
		if f, _ := searchAll(admin, "q="+url.QueryEscape(secret)); len(f.Groups) != 0 {
			t.Errorf("%q is matched: %v", secret, f.names())
		}
	}
	if _, body := searchAll(admin, "q=zorble"); strings.Contains(body, "PLANTED") || strings.Contains(body, "argon2") {
		t.Errorf("a secret is returned: %s", body)
	}

	// In an organization its results come first, and "only" drops the rest.
	in, _ := searchAll(admin, "q=zorble&siteId="+gsite.ID)
	if in.Organization == nil || in.Organization.ID != globex.ID || in.Groups[0].Items[0].Name != "zorble-pc-globex" || len(in.Groups[0].Items) != 3 {
		t.Fatalf("preferred: %+v", in)
	}
	for _, context := range []string{"organizationId=" + globex.ID, "deviceId=" + devices["globex"]} {
		only, _ := searchAll(admin, "q=zorble&only=true&"+context)
		for _, g := range only.Groups {
			for _, i := range g.Items {
				if i.OrganizationName != "zorble Globex" && g.Kind != "user" {
					t.Errorf("only Globex, but %s %+v", g.Kind, i)
				}
			}
		}
		if len(only.Groups) < 10 {
			t.Errorf("only Globex finds %v", only.names())
		}
	}
	// Context the person cannot see names no organization.
	if f, _ := searchAll(tech, "q=zorble&organizationId="+globex.ID+"&only=true"); f.Organization != nil {
		t.Errorf("the technician is told of %+v", f.Organization)
	}

	// No more than eight of a kind, and the rest are counted.
	exec(t, h, `INSERT INTO devices (organization_id, site_id, name) SELECT $1, $2, 'quux-'||g FROM generate_series(1, 11) g`, acme, hq.ID)
	many, _ := searchAll(admin, "q=quux")
	if len(many.Groups) != 1 || len(many.Groups[0].Items) != 8 || many.Groups[0].More != 3 || many.Groups[0].Capped {
		t.Errorf("eight and three more: %+v", many)
	}

	for _, bad := range []string{"", "q=a", "q=%00%00", "q=" + strings.Repeat("a", 201), "q=ab&only=maybe", "q=ab&siteId=nope"} {
		wantStatus(t, admin.do("GET", "/api/v1/search/all?"+bad, nil), http.StatusUnprocessableEntity, "validation_failed")
	}
	wantStatus(t, h.client().do("GET", "/api/v1/search/all?q=zorble", nil), http.StatusUnauthorized, "")
}
