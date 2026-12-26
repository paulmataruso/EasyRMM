//go:build integration

package jobs

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/guardian"
)

// The guardian copy of ADR-0115 section 8.5 (W3-6b) through the real winmod path, the real guardian actions and a real PostgreSQL: the
// receive on B (Branch), the send on A (HQ) and the import on B, and that the envelope, the only thing that carries a private key (encrypted
// to B's one-time key), is never in a job's stored parameters, an audit row, a served result or the database once it was used.

// copyFixture is a pair fixture with the reads a copy needs: A's local guardian (exportable), B's client without it.
type copyFixture struct {
	*pairFixture
	pub      map[string]any // the receive's one-time key, its public half, as the journal lists it
	envelope string
}

func copyFixtureNew(t *testing.T) *copyFixture {
	t.Helper()
	c := &copyFixture{pairFixture: pairFixtureNew(t)}
	c.read(c.a, hostGuardiansJSON(tpmHV1Sign, tpmHV1Enc), time.Minute)
	c.read(c.b, hostGuardiansJSON(tpmHV2Sign, tpmHV2Enc), time.Minute)
	mod := make([]byte, 384)
	_, _ = rand.Read(mod)
	mod[0] |= 0x80
	sum := sha256.Sum256(mod)
	c.pub = map[string]any{"modulus": base64.StdEncoding.EncodeToString(mod), "exponent": "AQAB", "keyId": hex.EncodeToString(sum[:])}
	env := make([]byte, 5523)
	_, _ = rand.Read(env)
	c.envelope = base64.StdEncoding.EncodeToString(env)
	return c
}

// read stores a host's host_guardians read, taken that long ago.
func (c *copyFixture) read(dev uuid.UUID, data string, age time.Duration) {
	c.t.Helper()
	c.exec(`DELETE FROM windows_module_snapshots WHERE device_id = $1 AND action = $2`, dev, guardian.GuardiansAction)
	c.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data) VALUES ($1, 'hyperv', $2, '', now() - make_interval(secs => $3), false, $4)`,
		dev, guardian.GuardiansAction, age.Seconds(), data)
}

func (c *copyFixture) receive(who access.Caller, op, pair uuid.UUID, source, sign string) (*WinmodRun, error) {
	p := map[string]any{"opId": op.String(), "pairOpId": pair.String(), "peerDeviceId": c.a.String(), "sourceName": source,
		"signingThumbprint": sign, "encryptionThumbprint": tpmHV1Enc}
	return c.svc.RunWinmod(c.ctx, who, WinmodInput{DeviceID: c.b, Action: guardian.ReceiveAction, Params: json.RawMessage(jsonOf(p)),
		Confirm: guardian.ReceiveAction + ":" + source})
}

func (c *copyFixture) send(who access.Caller, recv uuid.UUID, sign string) (*WinmodRun, error) {
	p := map[string]any{"device": "HV-A", "pairOpId": recv.String(), "peerDeviceId": c.b.String(), "signingThumbprint": sign, "encryptionThumbprint": tpmHV1Enc}
	return c.svc.RunWinmod(c.ctx, who, WinmodInput{DeviceID: c.a, Action: guardian.SendAction, Params: json.RawMessage(jsonOf(p)), Confirm: guardian.SendAction + ":HV-A"})
}

func (c *copyFixture) importIt(who access.Caller, recv uuid.UUID, epoch int, source string) (*WinmodRun, error) {
	p := map[string]any{"opId": recv.String(), "epoch": epoch, "sourceName": source}
	return c.svc.RunWinmod(c.ctx, who, WinmodInput{DeviceID: c.b, Action: guardian.ImportAction, Params: json.RawMessage(jsonOf(p)),
		Confirm: guardian.ImportAction + ":" + source})
}

// waits has B's journal say the receive runs at its await step, with its one-time key.
func (c *copyFixture) waits(recv uuid.UUID) {
	c.t.Helper()
	steps := `[{"name":"key","state":"done"},{"name":"await","state":"running","await":true},{"name":"forget_key","state":"pending"}]`
	out := fmt.Sprintf(`[{"index":0,"kind":"key","value":"EasyRMM-guardian-receive-%s","step":0,"state":"exists","leftoverCandidate":false,"size":null,"publicKey":%s}]`,
		recv, jsonOf(c.pub))
	e := fmt.Sprintf(`{"opId":%q,"kind":"guardian_receive","action":"guardian_receive","vmId":null,"vmName":null,"hostName":"HV-B","state":"running","epoch":1,"revision":4,"percent":33,"steps":%s,"outputs":%s}`,
		recv, steps, out)
	c.status(c.b, "["+e+"]", `[]`, 0)
}

// sent has A answer the send with the envelope.
func (c *copyFixture) sent(run *WinmodRun, recv uuid.UUID) {
	c.t.Helper()
	raw, _ := base64.StdEncoding.DecodeString(c.envelope)
	sum := sha256.Sum256(raw)
	data := jsonOf(map[string]any{"pairOpId": recv.String(), "signingThumbprint": tpmHV1Sign, "encryptionThumbprint": tpmHV1Enc,
		"keyId": c.pub["keyId"], "envelope": c.envelope, "envelopeLength": len(raw), "envelopeSha256": hex.EncodeToString(sum[:])})
	c.complete(c.a, run.RunID, hvLine(true, data, ""))
}

// nowhere: the envelope (and a piece of it) is in no job's parameters or output, no audit row, no record, no snapshot, no secret but
// sealed, and, once it was used or dropped (kept false), no stored result.
func (c *copyFixture) nowhere(what string, kept bool) {
	c.t.Helper()
	piece := c.envelope[100:164]
	for _, q := range []string{
		`SELECT coalesce(string_agg(params::text, ' '), '') FROM jobs`, `SELECT coalesce(string_agg(winmod::text, ' '), '') FROM jobs`,
		`SELECT coalesce(string_agg(coalesce(stdout, '') || coalesce(stderr, '') || coalesce(error, ''), ' '), '') FROM job_runs`,
		`SELECT coalesce(string_agg(details::text, ' '), '') FROM audit_log`, `SELECT coalesce(string_agg(data::text, ' '), '') FROM winmod_run_results`,
		`SELECT coalesce(string_agg(detail::text || outputs::text || steps::text, ' '), '') FROM hyperv_operations`,
		`SELECT coalesce(string_agg(data::text, ' '), '') FROM windows_module_snapshots`, `SELECT coalesce(string_agg(sealed, ' '), '') FROM winmod_job_secrets`,
	} {
		if kept && strings.Contains(q, "winmod_run_results") {
			continue
		}
		if strings.Contains(c.asOwnerStr(q), piece) {
			c.t.Errorf("%s: the envelope is in %s", what, q)
		}
	}
}

// asOwnerStr reads as the owner, past the runtime role's column grants (a run's output).
func (c *copyFixture) asOwnerStr(q string) string {
	c.t.Helper()
	conn, err := pgx.Connect(c.ctx, c.super)
	if err != nil {
		c.t.Fatal(err)
	}
	defer func() { _ = conn.Close(c.ctx) }()
	var s string
	if err := conn.QueryRow(c.ctx, q).Scan(&s); err != nil {
		c.t.Fatal(err)
	}
	return s
}

func TestHyperVGuardianCopy(t *testing.T) {
	c := copyFixtureNew(t)
	// What the jobs service logs, kept to look for the envelope at the end.
	var logs bytes.Buffer
	c.svc.log = slog.New(slog.NewTextHandler(&logs, &slog.HandlerOptions{Level: slog.LevelDebug}))
	recv, pair := uuid.New(), uuid.New()

	// ---- the receive, on B ----
	// The typed name is the source host's.
	if _, err := c.receive(c.admin, uuid.New(), pair, "HV-B", tpmHV1Sign); err == nil {
		t.Error("a receive with the wrong host's name was accepted")
	}
	// hyperv.trust: a technician has none; a site administrator of HQ only has none at B's site.
	if _, err := c.receive(c.tech, uuid.New(), pair, "HV-A", tpmHV1Sign); err == nil {
		t.Error("a technician received a guardian")
	}
	// A guardian A does not list, or cannot export, is not copied; neither is one B holds already, nor without fresh reads.
	if code := conflictCode(t, func() error { _, err := c.receive(c.admin, uuid.New(), pair, "HV-A", tpmHV2Sign); return err }()); code != hyperv.CodeGuardianMismatch {
		t.Errorf("a guardian A does not have: %s", code)
	}
	c.read(c.a, strings.Replace(hostGuardiansJSON(tpmHV1Sign, tpmHV1Enc), `"exportable":true`, `"exportable":false`, 1), time.Minute)
	if code := conflictCode(t, func() error { _, err := c.receive(c.admin, uuid.New(), pair, "HV-A", tpmHV1Sign); return err }()); code != hyperv.CodeGuardianNotExportable {
		t.Errorf("a guardian A cannot export: %s", code)
	}
	c.read(c.a, hostGuardiansJSON(tpmHV1Sign, tpmHV1Enc), time.Minute)
	c.read(c.b, hostGuardiansJSON(tpmHV1Sign, tpmHV1Enc), time.Minute)
	if code := conflictCode(t, func() error { _, err := c.receive(c.admin, uuid.New(), pair, "HV-A", tpmHV1Sign); return err }()); code != hyperv.CodeGuardianHere {
		t.Errorf("a guardian B holds: %s", code)
	}
	c.read(c.b, hostGuardiansJSON(tpmHV2Sign, tpmHV2Enc), 11*time.Minute)
	if code := conflictCode(t, func() error { _, err := c.receive(c.admin, uuid.New(), pair, "HV-A", tpmHV1Sign); return err }()); code != hyperv.CodeGuardianNotRead {
		t.Errorf("an old read of B: %s", code)
	}
	c.read(c.b, hostGuardiansJSON(tpmHV2Sign, tpmHV2Enc), time.Minute)
	if n := c.count(`SELECT count(*) FROM hyperv_operations`); n != 0 {
		t.Fatalf("%d records after refusals", n)
	}

	run, err := c.receive(c.admin, recv, pair, "HV-A", tpmHV1Sign)
	if err != nil {
		t.Fatal(err)
	}
	// B's record names A, so both hosts see it and are audited; it keeps what the copy is of.
	if c.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND kind = 'guardian_receive' AND device_id = $2 AND peer_device_ids = ARRAY[$3::uuid]
		AND detail->'bind'->>'signingThumbprint' = $4 AND detail->>'role' = 'receive' AND detail->>'pairOpId' = $5`, recv, c.b, c.a, tpmHV1Sign, pair.String()) != 1 {
		t.Error("no record of the receive, or it does not name A and the guardian")
	}
	if p := c.jobParams(run.JobID); p["_guardianName"] != "EasyRMM HV-A "+recv.String()[:8] {
		t.Errorf("params %v", p)
	}
	if c.audited("hyperv.operation_recorded", recv, c.a) != 1 || c.audited("hyperv.operation_recorded", recv, c.b) != 1 {
		t.Error("the receive is not audited on both hosts")
	}
	// A second copy of the same guardian to B waits for this one.
	if code := conflictCode(t, func() error { _, err := c.receive(c.admin, uuid.New(), uuid.New(), "HV-A", tpmHV1Sign); return err }()); code != hyperv.CodeGuardianCopyOpen {
		t.Errorf("a second copy: %s", code)
	}
	c.started(c.b, run, recv)

	// ---- the send, on A ----
	// Not before the receive waits, with its key, by a read of the last two minutes.
	if code := conflictCode(t, func() error { _, err := c.send(c.admin, recv, tpmHV1Sign); return err }()); code != hyperv.CodeReceiveNotReady {
		t.Errorf("a send before the receive waits: %s", code)
	}
	c.waits(recv)
	if code := conflictCode(t, func() error { _, err := c.send(c.admin, recv, tpmHV2Sign); return err }()); code != hyperv.CodePairMismatch {
		t.Errorf("a send of another guardian: %s", code)
	}
	if code := conflictCode(t, func() error { _, err := c.send(c.admin, uuid.New(), tpmHV1Sign); return err }()); code != hyperv.CodePairMismatch {
		t.Errorf("a send to no receive: %s", code)
	}
	// The import has nothing to import yet.
	if code := conflictCode(t, func() error { _, err := c.importIt(c.admin, recv, 1, "HV-A"); return err }()); code != hyperv.CodeEnvelopeMissing {
		t.Errorf("an import before the send: %s", code)
	}
	srun, err := c.send(c.admin, recv, tpmHV1Sign)
	if err != nil {
		t.Fatal(err)
	}
	if p := c.jobParams(srun.JobID); jsonOf(p["_receiveKey"]) != jsonOf(c.pub) {
		t.Errorf("the send carries %v, not the receive's key", p["_receiveKey"])
	}
	if c.audited("hyperv.guardian_send_requested", recv, c.a) != 1 || c.audited("hyperv.guardian_send_requested", recv, c.b) != 1 {
		t.Error("the send is not audited on both hosts")
	}
	c.sent(srun, recv)
	// The envelope is kept for the import, withheld from every read of the result; its length and SHA-256 are audited on both hosts.
	if c.count(`SELECT count(*) FROM winmod_run_results WHERE run_id = $1 AND data ? 'envelope'`, srun.RunID) != 1 {
		t.Fatal("the envelope is not kept for the import")
	}
	res, err := c.svc.ReadWinmodResult(c.ctx, c.admin, srun.RunID)
	if err != nil || res.Data == nil || strings.Contains(string(res.Data), "envelope\"") || !strings.Contains(string(res.Data), "envelopeSha256") {
		t.Errorf("the served result %s, %v", res.Data, err)
	}
	if c.audited("hyperv.guardian_sent", recv, c.a) != 1 || c.audited("hyperv.guardian_sent", recv, c.b) != 1 ||
		!strings.Contains(c.str(`SELECT details::text FROM audit_log WHERE action = 'hyperv.guardian_sent' LIMIT 1`), `"envelopeLength": 5523`) {
		t.Error("the envelope's length and SHA-256 are not audited on both hosts")
	}

	// ---- the import, on B ----
	if _, err := c.importIt(c.admin, recv, 1, "HV-B"); err == nil {
		t.Error("an import with the wrong host's name was accepted")
	}
	if code := codeOf(t, func() error { _, err := c.importIt(c.admin, recv, 5, "HV-A"); return err }()); code != "stale_request" {
		t.Errorf("another epoch: %s", code)
	}
	irun, err := c.importIt(c.admin, recv, 1, "HV-A")
	if err != nil {
		t.Fatal(err)
	}
	// The job carries the envelope as a sealed secret only; delivered once, in the signed parameters, and gone afterwards.
	if c.count(`SELECT count(*) FROM winmod_job_secrets WHERE job_id = $1 AND name = 'envelope'`, irun.JobID) != 1 {
		t.Fatal("the import's job has no sealed envelope")
	}
	c.nowhere("after the import was asked", true)
	if c.audited("hyperv.operation_guardian_import", recv, c.a) != 1 || c.audited("hyperv.operation_guardian_import", recv, c.b) != 1 ||
		!strings.Contains(c.str(`SELECT details::text FROM audit_log WHERE action = 'hyperv.operation_guardian_import' LIMIT 1`), c.pub["keyId"].(string)) {
		t.Error("the import is not audited on both hosts with the key it opens the envelope with")
	}
	resp, err := c.svc.Poll(c.ctx, c.b, []string{agentproto.CapJobPwsh, agentproto.CapJobParams})
	if err != nil || len(resp.Jobs) != 1 {
		t.Fatalf("poll %+v, %v", resp, err)
	}
	pl, err := agentproto.VerifyJob(c.fixture.key, resp.Jobs[0], c.b.String(), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]any
	if err := json.Unmarshal(pl.Params, &got); err != nil || got[guardian.EnvelopeSecret] != c.envelope || got["opId"] != recv.String() {
		t.Errorf("delivered params carry no envelope: %v", err)
	}
	if c.count(`SELECT count(*) FROM winmod_job_secrets`) != 0 {
		t.Error("the sealed envelope survived delivery")
	}
	if st, err := c.svc.Start(c.ctx, c.b, irun.RunID); err != nil || !st.Proceed {
		t.Fatal(st, err)
	}
	imported := fmt.Sprintf(`{"opId":%q,"epoch":1,"state":"running","guardianName":"EasyRMM HV-A %s","signingThumbprint":%q,"encryptionThumbprint":%q,"certificatesAdded":2,"exportable":false,"keyDeleted":true}`,
		recv, recv.String()[:8], tpmHV1Sign, tpmHV1Enc)
	if err := c.svc.Result(c.ctx, c.b, irun.RunID, agentproto.ResultRequest{Status: StatusSucceeded, ExitCode: ptr(0), Stdout: hvLine(true, imported, "")}); err != nil {
		t.Fatal(err)
	}
	// Used once: A's result with the envelope is gone; what B added is audited on both hosts; the envelope is nowhere.
	if c.count(`SELECT count(*) FROM winmod_run_results WHERE action = $1`, guardian.SendAction) != 0 {
		t.Error("the send's envelope survived the import")
	}
	if c.audited("hyperv.guardian_imported", recv, c.a) != 1 || c.audited("hyperv.guardian_imported", recv, c.b) != 1 {
		t.Error("the import's result is not audited on both hosts")
	}
	c.nowhere("after the import", false)
	if strings.Contains(logs.String(), c.envelope[100:164]) {
		t.Error("the envelope is in a log line")
	}
}

// An envelope is kept ten minutes, and not after its receive ended: the watcher drops it, and an import then has nothing to import. A
// person can cancel a copy before the import at any time (there is no send record to wait for).
func TestHyperVGuardianCopyEnvelopeExpires(t *testing.T) {
	c := copyFixtureNew(t)
	recv := uuid.New()
	run, err := c.receive(c.admin, recv, uuid.New(), "HV-A", tpmHV1Sign)
	if err != nil {
		t.Fatal(err)
	}
	c.started(c.b, run, recv)
	c.waits(recv)
	srun, err := c.send(c.admin, recv, tpmHV1Sign)
	if err != nil {
		t.Fatal(err)
	}
	c.sent(srun, recv)
	c.asOwner(`UPDATE winmod_run_results SET created_at = now() - interval '11 minutes' WHERE run_id = $1`, srun.RunID)
	if code := conflictCode(t, func() error { _, err := c.importIt(c.admin, recv, 1, "HV-A"); return err }()); code != hyperv.CodeEnvelopeMissing {
		t.Errorf("an import of an old envelope: %s", code)
	}
	if err := c.hv.Tick(c.ctx); err != nil {
		t.Fatal(err)
	}
	if c.count(`SELECT count(*) FROM winmod_run_results WHERE run_id = $1`, srun.RunID) != 0 {
		t.Error("an envelope older than ten minutes was kept")
	}
	c.nowhere("after the expiry", false)

	// Cancel the copy: a person releases the waiting receive, though a send ran.
	c.waits(recv)
	if _, err := c.svc.RunWinmod(c.ctx, c.admin, WinmodInput{DeviceID: c.b, Action: hyperv.PairEndAction,
		Params: json.RawMessage(fmt.Sprintf(`{"opId":%q,"epoch":1}`, recv))}); err != nil {
		t.Fatalf("cancel the copy: %v", err)
	}
	if code := conflictCode(t, func() error { _, err := c.send(c.admin, recv, tpmHV1Sign); return err }()); code != hyperv.CodeReceiveNotReady {
		t.Errorf("a send to a canceled copy: %s", code)
	}
	if code := codeOf(t, func() error { _, err := c.importIt(c.admin, recv, 1, "HV-A"); return err }()); code != "copy_not_waiting" {
		t.Errorf("an import into a canceled copy: %s", code)
	}
}
