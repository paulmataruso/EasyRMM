//go:build integration

package agentapi_test

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/qaticket"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/agentlogs"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/bmc"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/hardware"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/agentapi"
	"github.com/paulmataruso/easyrmm/server/internal/inventory"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/quickassist"
	"github.com/paulmataruso/easyrmm/server/internal/software"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// TestAgentEndpointRefusals sends the signed endpoints the input they must
// refuse (wrong content type, malformed JSON, trailing data, a body over the
// limit, a run id that is not one, a run of another device, an unknown
// ticket, a volume nobody reported) to the real handlers over the real
// database, and checks the answer's status and code.
func TestAgentEndpointRefusals(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	au := audit.New(inst.DB, time.Now)
	_, jobKey, _ := ed25519.GenerateKey(rand.Reader)
	_, qaKey, _ := ed25519.GenerateKey(rand.Reader)
	_, ksKey, _ := ed25519.GenerateKey(rand.Reader)

	svc := agents.New(inst.DB, au, nil, log)
	jobSvc := jobs.New(inst.DB, au, jobkeys.Static(jobKey), time.Hour, time.Hour, log)
	api, err := agentapi.New(svc, nil, []agentapi.Address{{URL: "https://rmm.example.com"}}, nil, log)
	if err != nil {
		t.Fatal(err)
	}
	hw := hardware.New(inst.DB, time.Hour, time.Hour, log)
	api.WithJobs(jobSvc).
		WithInventory(inventory.New(inst.DB, time.Hour, log)).
		WithHardware(hw).
		WithBMC(bmc.New(inst.DB, au, nil, hw, nil, log)).
		WithAgentLogs(agentlogs.New(inst.DB, au, 1, log)).
		WithEscrow(keystore.New(inst.DB, au, nil, jobkeys.Static(ksKey), log)).
		WithQuickAssist(quickassist.New(inst.DB, au, qaKey, "https://rmm.example.com")).
		WithPackages(&packageStore{t: t})
	srv := httptest.NewServer(api.Handler())
	t.Cleanup(srv.Close)

	var site uuid.UUID
	if err := inst.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var org uuid.UUID
		if err := tx.QueryRow(ctx, `INSERT INTO organizations (name) VALUES ('Refusals') RETURNING id`).Scan(&org); err != nil {
			return err
		}
		return tx.QueryRow(ctx, `INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org).Scan(&site)
	}); err != nil {
		t.Fatal(err)
	}
	tok, err := svc.CreateToken(ctx, access.System("test"), site, agents.TokenInput{Name: "t", ExpiresInDays: 1})
	if err != nil {
		t.Fatal(err)
	}
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	resp, err := svc.Enroll(ctx, netip.MustParseAddr("192.0.2.10"), agentproto.EnrollRequest{
		Token: tok.Secret, PublicKey: base64.StdEncoding.EncodeToString(key.Public().(ed25519.PublicKey)),
		Facts: agentproto.Facts{Hostname: "h", Platform: "linux", Arch: "amd64", AgentVersion: "1"},
	})
	if err != nil {
		t.Fatal(err)
	}
	dev := resp.DeviceID

	type answer struct {
		code int
		body string
	}
	send := func(path, contentType string, body []byte) answer {
		t.Helper()
		req, _ := http.NewRequest(http.MethodPost, srv.URL+path, bytes.NewReader(body))
		auth, _ := agentproto.Sign(key, dev, http.MethodPost, path, body, time.Now())
		req.Header.Set("Authorization", auth)
		if contentType != "" {
			req.Header.Set("Content-Type", contentType)
		}
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("%s: %v", path, err)
		}
		defer func() { _ = r.Body.Close() }()
		b, _ := io.ReadAll(r.Body)
		return answer{r.StatusCode, string(b)}
	}
	const js = "application/json"
	want := func(name string, a answer, code int, in string) {
		t.Helper()
		if a.code != code || !strings.Contains(a.body, in) {
			t.Errorf("%s: got %d %q, want %d containing %q", name, a.code, a.body, code, in)
		}
	}

	// Every JSON endpoint refuses what is not one JSON object.
	jsonRoutes := []string{
		agentproto.PathHeartbeat, agentproto.PathRemoved, agentproto.PathUninstalled, agentproto.PathTamper, agentproto.PathJobsPoll, agentproto.PathAgentLogs,
		agentproto.PathEscrowVolumes, agentproto.PathEscrow,
		qaticket.PathEnd, qaticket.PathMesh, qaticket.PathInstall,
		"/api/agent/v1/jobs/" + uuid.NewString() + "/result",
		"/api/agent/v1/jobs/" + uuid.NewString() + "/live-output",
	}
	for _, p := range jsonRoutes {
		want(p+" content type", send(p, "text/plain", []byte(`{}`)), http.StatusUnsupportedMediaType, "unsupported_media_type")
		want(p+" malformed", send(p, js, []byte(`{"x":`)), http.StatusBadRequest, "not valid JSON")
		want(p+" trailing", send(p, js, []byte(`{} {}`)), http.StatusBadRequest, "single JSON object")
	}
	// The inventory and hardware reports are JSON documents kept as sent.
	for _, p := range []string{agentproto.PathInventory, agentproto.PathHardware} {
		want(p+" content type", send(p, "text/plain", []byte(`{}`)), http.StatusUnsupportedMediaType, "unsupported_media_type")
		a := send(p, js, []byte(`not json`))
		if a.code != http.StatusBadRequest {
			t.Errorf("%s malformed: got %d %q, want 400", p, a.code, a.body)
		}
	}

	// The BMC reader's requests (ADR-0098): a computer that is not a site's reader is told of no
	// controllers, and a reading of a controller it does not read is dropped.
	want("bmc targets, not the reader", send(agentproto.PathBMCTargets, js, []byte(`{}`)), http.StatusOK, `"targets":[]`)
	want("bmc readings content type", send(agentproto.PathBMCReadings, "text/plain", []byte(`{}`)), http.StatusUnsupportedMediaType, "unsupported_media_type")
	want("bmc readings malformed", send(agentproto.PathBMCReadings, js, []byte(`{"readings":`)), http.StatusBadRequest, "not valid JSON")
	want("bmc readings, not the reader", send(agentproto.PathBMCReadings, js, []byte(`{"readings":[{"id":"`+uuid.NewString()+`","report":{"state":"read"}},{"id":"nope","report":{}}]}`)), http.StatusNoContent, "")
	want("bmc readings oversize", send(agentproto.PathBMCReadings, js, bytes.Repeat([]byte("a"), agentproto.MaxBMCBody+1)), http.StatusRequestEntityTooLarge, "body_too_large")

	// Bodies over each endpoint's limit.
	want("heartbeat oversize", send(agentproto.PathHeartbeat, js, bytes.Repeat([]byte("a"), agentproto.MaxBody+1)), http.StatusRequestEntityTooLarge, "body_too_large")
	want("escrow volumes oversize", send(agentproto.PathEscrowVolumes, js, bytes.Repeat([]byte("a"), agentproto.MaxEscrowVolumesBody+1)), http.StatusRequestEntityTooLarge, "body_too_large")
	want("escrow oversize", send(agentproto.PathEscrow, js, bytes.Repeat([]byte("a"), agentproto.MaxEscrowBody+1)), http.StatusRequestEntityTooLarge, "body_too_large")
	want("logs oversize", send(agentproto.PathAgentLogs, js, bytes.Repeat([]byte("a"), agentproto.MaxLogBody+1)), http.StatusRequestEntityTooLarge, "body_too_large")
	want("inventory oversize", send(agentproto.PathInventory, js, bytes.Repeat([]byte("a"), agentproto.MaxInventoryBody+1)), http.StatusRequestEntityTooLarge, "body_too_large")
	want("hardware oversize", send(agentproto.PathHardware, js, bytes.Repeat([]byte("a"), agentproto.MaxHardwareBody+1)), http.StatusRequestEntityTooLarge, "body_too_large")
	want("result oversize", send("/api/agent/v1/jobs/"+uuid.NewString()+"/result", js, bytes.Repeat([]byte("a"), agentproto.MaxResultBody+1)), http.StatusRequestEntityTooLarge, "body_too_large")

	// Job runs: a name that is no run, and a run this device does not have.
	want("start, not a run id", send("/api/agent/v1/jobs/nope/start", js, nil), http.StatusNotFound, "run_not_found")
	want("start, no such run", send("/api/agent/v1/jobs/"+uuid.NewString()+"/start", js, nil), http.StatusNotFound, "run_not_found")
	want("result, not a run id", send("/api/agent/v1/jobs/nope/result", js, []byte(`{}`)), http.StatusNotFound, "run_not_found")
	want("result, no such run", send("/api/agent/v1/jobs/"+uuid.NewString()+"/result", js, []byte(`{"status":"succeeded"}`)), http.StatusBadRequest, "result_invalid")

	// A large input goes only to a run this device has, signed, and by a number.
	getInput := func(path string, signed bool) answer {
		t.Helper()
		req, _ := http.NewRequest(http.MethodGet, srv.URL+path, nil)
		if signed {
			auth, _ := agentproto.Sign(key, dev, http.MethodGet, path, nil, time.Now())
			req.Header.Set("Authorization", auth)
		}
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("%s: %v", path, err)
		}
		defer func() { _ = r.Body.Close() }()
		b, _ := io.ReadAll(r.Body)
		return answer{r.StatusCode, string(b)}
	}
	input := "/api/agent/v1/jobs/" + uuid.NewString() + "/inputs/ca.zip"
	want("input, not signed", getInput(input+"?index=0", false), http.StatusUnauthorized, "")
	want("input, not a run id", getInput("/api/agent/v1/jobs/nope/inputs/ca.zip?index=0", true), http.StatusNotFound, "run_not_found")
	want("input, no such run", getInput(input+"?index=0", true), http.StatusNotFound, "run_not_found")
	want("input, no index", getInput(input, true), http.StatusBadRequest, "")

	// A running script's output goes only to a run this device has.
	want("live output, not a run id", send("/api/agent/v1/jobs/nope/live-output", js, []byte(`{}`)), http.StatusNotFound, "run_not_found")
	if a := send("/api/agent/v1/jobs/"+uuid.NewString()+"/live-output", js, []byte(`{"position":0,"tail":"x"}`)); a.code < 400 || a.code >= 500 {
		t.Errorf("live output, no such run: got %d %q, want a 4xx", a.code, a.body)
	}

	// A private package is served, signed, to the device that asks for one that is there; one that is not is not found.
	get := func(path string) answer {
		t.Helper()
		req, _ := http.NewRequest(http.MethodGet, srv.URL+path, nil)
		auth, _ := agentproto.Sign(key, dev, http.MethodGet, path, nil, time.Now())
		req.Header.Set("Authorization", auth)
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("%s: %v", path, err)
		}
		defer func() { _ = r.Body.Close() }()
		b, _ := io.ReadAll(r.Body)
		if r.StatusCode == http.StatusOK && (r.Header.Get("X-Checksum-Sha256") != packageSHA || r.Header.Get("Content-Type") != "application/octet-stream") {
			t.Errorf("%s: headers %v", path, r.Header)
		}
		return answer{r.StatusCode, string(b)}
	}
	want("a package", get(agentproto.PathSoftwarePackage(packageID.String(), 0)), http.StatusOK, "the installer")
	want("the rest of a broken download", get(agentproto.PathSoftwarePackage(packageID.String(), 4)), http.StatusOK, "installer")
	want("an offset past the end", get(agentproto.PathSoftwarePackage(packageID.String(), 99)), http.StatusNotFound, "not_found")
	want("a package that is not there", get(agentproto.PathSoftwarePackage(uuid.NewString(), 0)), http.StatusNotFound, "not_found")
	want("a package id that is not one", get(agentproto.PathSoftwarePackage("nope", 0)), http.StatusNotFound, "not_found")

	// A heartbeat that carries what the build accepts keeps it on the device.
	a := send(agentproto.PathHeartbeat, js, []byte(`{"facts":{"hostname":"h","platform":"linux","arch":"amd64","agentVersion":"1"},"accepts":["script.run"]}`))
	if a.code != http.StatusOK {
		t.Fatalf("heartbeat with accepts: %d %q", a.code, a.body)
	}
	var kept []string
	if err := inst.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT agent_accepts FROM devices WHERE id = $1`, dev).Scan(&kept)
	}); err != nil {
		t.Fatal(err)
	}
	if len(kept) != 1 || kept[0] != "script.run" {
		t.Errorf("the heartbeat's accepts were not kept: %v", kept)
	}

	// The report for signed settings (ADR-0058) is read from the wire: a
	// heartbeat carrying it is answered, and one with a malformed report (a key
	// reported at a negative version) is answered too, its report ignored.
	want("heartbeat with the settings report", send(agentproto.PathHeartbeat, js, []byte(`{"facts":{"hostname":"h","platform":"linux","arch":"amd64","agentVersion":"1"},`+
		`"capabilities":{"accepts":["settings.v1"],"settings":{"agent.heartbeat_seconds":1}},"settings":{"version":0},"heartbeatSeconds":60}`)), http.StatusOK, `"heartbeatSeconds"`)
	want("heartbeat with a malformed settings report", send(agentproto.PathHeartbeat, js, []byte(`{"facts":{"hostname":"h","platform":"linux","arch":"amd64","agentVersion":"1"},`+
		`"capabilities":{"accepts":["settings.v1"],"settings":{"agent.heartbeat_seconds":-1}},"settings":{"version":0}}`)), http.StatusOK, `"heartbeatSeconds"`)

	// Escrow: a report of no volumes needs nothing, and a record that
	// names nothing is refused, never stored.
	want("escrow volumes, none", send(agentproto.PathEscrowVolumes, js, []byte(`{}`)), http.StatusOK, `"need"`)
	want("escrow upload, empty record", send(agentproto.PathEscrow, js, []byte(`{}`)), http.StatusBadRequest, "escrow_invalid")

	// Quick Assist: a ticket nobody issued, and a device with no session.
	want("qa enroll content type", func() answer {
		req, _ := http.NewRequest(http.MethodPost, srv.URL+qaticket.PathEnroll, strings.NewReader(`{}`))
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer func() { _ = r.Body.Close() }()
		b, _ := io.ReadAll(r.Body)
		return answer{r.StatusCode, string(b)}
	}(), http.StatusUnsupportedMediaType, "unsupported_media_type")
	for name, body := range map[string]string{"malformed": `{"ticket":`, "unknown ticket": `{"ticket":"AAAA","publicKey":"AAAA","code":"1"}`} {
		req, _ := http.NewRequest(http.MethodPost, srv.URL+qaticket.PathEnroll, strings.NewReader(body))
		req.Header.Set("Content-Type", js)
		r, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		_ = r.Body.Close()
		if r.StatusCode < 400 || r.StatusCode >= 500 {
			t.Errorf("qa enroll %s: got %d, want a 4xx", name, r.StatusCode)
		}
	}
	for _, p := range []string{qaticket.PathStatus, qaticket.PathConverted} {
		if a := send(p, js, []byte(`{}`)); a.code < 400 {
			t.Errorf("%s for a device with no Quick Assist session: got %d %q, want an error", p, a.code, a.body)
		}
	}
	for _, p := range []string{qaticket.PathEnd, qaticket.PathMesh, qaticket.PathInstall} {
		if a := send(p, js, []byte(`{}`)); a.code < 400 {
			t.Errorf("%s for a device with no Quick Assist session: got %d %q, want an error", p, a.code, a.body)
		}
	}

	// An agent that says it is uninstalled without a request (ADR-0053,
	// ADR-0056): a package kind that is none is refused; a good report, and a
	// removal report nobody asked for, mark the device and delete nothing.
	marked := func(installer string) bool {
		var n int
		if err := inst.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, `SELECT count(*) FROM devices WHERE id = $1 AND agent_uninstalled_at IS NOT NULL
				AND coalesce(agent_uninstalled_installer, '') = $2`, dev, installer).Scan(&n)
		}); err != nil {
			t.Fatal(err)
		}
		return n == 1
	}
	want("uninstalled, no package kind", send(agentproto.PathUninstalled, js, []byte(`{"installer":"zip"}`)), http.StatusBadRequest, "report_invalid")
	if a := send(agentproto.PathUninstalled, js, []byte(`{"installer":"msi"}`)); a.code != http.StatusNoContent || !marked("msi") {
		t.Fatalf("uninstalled: %d %q, marked %v", a.code, a.body, marked("msi"))
	}
	// A tamper report (ADR-0116): a kind that is none is refused, a good one is recorded as the device's alert.
	want("tamper, no kind", send(agentproto.PathTamper, js, []byte(`{"kind":"x"}`)), http.StatusBadRequest, "report_invalid")
	if a := send(agentproto.PathTamper, js, []byte(`{"kind":"service_stopped","at":"2026-12-17T10:00:00Z","detail":"sc stop"}`)); a.code != http.StatusNoContent {
		t.Fatalf("tamper: %d %q", a.code, a.body)
	}
	if a := send(agentproto.PathRemoved, js, []byte(`{"id":"nobody asked","removed":true}`)); a.code != http.StatusNoContent || !marked("msi") {
		t.Fatalf("removed without a request: %d %q", a.code, a.body)
	}

	// The agent's own removal report: one that is too long to be an id is
	// refused, a good one for a removal someone asked for deletes the
	// device, whose agent is then unknown.
	want("removed, id too long", send(agentproto.PathRemoved, js, []byte(`{"id":"`+strings.Repeat("a", 65)+`","removed":true}`)), http.StatusBadRequest, "report_invalid")
	// Someone asked for it (this server has no job key to sign the
	// instruction with, so the request is recorded as the service does).
	if err := inst.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `INSERT INTO device_removals (device_id, id) VALUES ($1, gen_random_uuid())`, dev)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	if a := send(agentproto.PathRemoved, js, []byte(`{"id":"x","removed":true}`)); a.code != http.StatusNoContent {
		t.Fatalf("removed: %d %q", a.code, a.body)
	}
	for _, p := range []string{agentproto.PathHeartbeat, agentproto.PathRemoved} {
		if a := send(p, js, []byte(`{}`)); a.code != http.StatusUnauthorized || !strings.Contains(a.body, "device_unknown") {
			t.Errorf("%s from a removed device: %d %q, want device_unknown", p, a.code, a.body)
		}
	}
	if a := send(agentproto.PathJobsPoll, js, []byte(`{}`)); a.code != http.StatusUnauthorized || !strings.Contains(a.body, "device_unknown") {
		t.Errorf("a poll from a removed device: %d %q, want device_unknown", a.code, a.body)
	}
}

// packageID is the one private package the test server has, with the checksum its entry carries.
var packageID = uuid.MustParse("6f1c0d0e-7d0b-4c43-9d0e-000000000001")

const packageSHA = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

// packageStore serves one package, as software.Service does for the device's organization.
type packageStore struct{ t *testing.T }

func (p *packageStore) ServePackage(_ context.Context, _, id uuid.UUID) (*software.Package, error) {
	if id != packageID {
		return nil, apperr.NotFound()
	}
	f, err := os.Create(filepath.Join(p.t.TempDir(), "installer.msi"))
	if err != nil {
		return nil, err
	}
	if _, err := f.WriteString("the installer"); err != nil {
		return nil, err
	}
	if _, err := f.Seek(0, io.SeekStart); err != nil {
		return nil, err
	}
	return &software.Package{File: f, Entry: &software.Entry{ID: id, SHA256: packageSHA, FileSize: int64(len("the installer")), UpdatedAt: time.Now()}}, nil
}
