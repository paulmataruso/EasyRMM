//go:build integration

// What the gateway's own packages leave open (ADR-0107, plan 14.3, package G7): the misuse cases of section 12.2 as a client of the
// real edge sees them, and the secrets scan. Everything else of sections 12.1, 12.2 and 13 is covered by the tests of G2, G3, G4a
// and G4b; docs/notes/feat-rdgw-ci.md maps each row to its test.
//
//nolint:bodyclose
package relay

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// tunnelAnswer plays a captured client up to the tunnel authorization with the token in the tunnel create, and returns everything
// the server answered as a transcript of packet types and result codes, until it ends the connection or has been quiet for a second.
// opened says a tunnel authorization was answered with success.
func (n *nenv) tunnelAnswer(srv *httptest.Server, cc captured, token string) (transcript string, opened bool) {
	n.t.Helper()
	ws := n.dialEdge(srv, cc.head)
	var create []byte
	for _, f := range cc.c2s {
		if pktType(f) == hvaccess.PktTypeTunnelCreate {
			create = f
		}
	}
	writePacket(n.t, ws, cc.c2s[0])
	readPacket(n.t, ws)
	writePacket(n.t, ws, withToken(n.t, create, token))
	writePacket(n.t, ws, cc.c2s[2])
	var parts []string
	for {
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		_, b, err := ws.Read(ctx)
		cancel()
		if err != nil {
			break
		}
		code := uint32(0)
		if len(b) >= 12 {
			code = binary.LittleEndian.Uint32(b[8:])
		}
		if pktType(b) == hvaccess.PktTypeTunnelAuthResponse && code == 0 {
			opened = true
		}
		parts = append(parts, fmt.Sprintf("%#x/%#x", pktType(b), code))
	}
	return strings.Join(parts, " "), opened
}

// Every way of presenting a token that must not open a tunnel, through the real edge and broker: the client's own view is the same
// refusal each time (the denial codes are not an oracle for guessing), and the server's rows and audit keep the reason.
func TestRdgwMisuseThroughTheEdge(t *testing.T) {
	n := newNative(t)
	_, srv := n.edgeServer()
	cc := loadCaptured(t, "M-1.jsonl")

	type result struct{ name, transcript string }
	var refused []result
	calls := 0
	check := func(name, token string, wantAudit string, id *uuid.UUID) {
		t.Helper()
		n.svc.native.armed.reset()
		n.resetLimit()
		// Each case comes from a client address of its own, so the lockout of ten failures from one key does not answer for them.
		calls++
		n.ip = netip.AddrFrom4([4]byte{198, 51, 100, byte(calls)})
		transcript, opened := n.tunnelAnswer(srv, cc, token)
		if opened {
			t.Errorf("%s: the edge opened a tunnel", name)
			return
		}
		refused = append(refused, result{name, transcript})
		if id != nil {
			found := waitFor(5*time.Second, func() bool {
				for _, d := range n.auditDetails(hvaccess.AuditRdgwTunnelDenied) {
					if d["sessionId"] == id.String() && d["reason"] == wantAudit {
						return true
					}
				}
				return false
			})
			if !found {
				t.Errorf("%s: the refusal is not audited as %q with its session", name, wantAudit)
			}
		}
	}

	// A token nobody made, and badly formed ones.
	_ = n.mustMint(n.admin, n.dev) // something is outstanding, so the gateway is armed for any key
	check("unknown", "ergw1_"+strings.Repeat("B", 43), "", nil)
	check("malformed: short", "ergw1_x", "", nil)
	check("malformed: alphabet", "ergw1_"+strings.Repeat("+", 43), "", nil)

	// Expired.
	res := n.mustMint(n.admin, n.dev)
	n.exec(`UPDATE hyperv_relay_sessions SET gateway_expires_at = now() - interval '1 second' WHERE id = $1`, res.SessionID)
	check("expired", tokenOf(t, res), "expired", &res.SessionID)

	// Used: the first tunnel redeems it (and opens), the second is told the token is used.
	res = n.mustMint(n.admin, n.dev)
	n.svc.native.armed.reset()
	if _, err := n.svc.Redeem(n.ctx, tokenOf(t, res), n.ip, "first"); err != nil {
		t.Fatal(err)
	}
	check("used", tokenOf(t, res), "used", &res.SessionID)

	// After its session ended.
	res = n.mustMint(n.admin, n.dev)
	n.svc.endByID(n.ctx, res.SessionID, hvaccess.CloseOperatorEnded)
	check("session ended", tokenOf(t, res), "", nil)

	// The person and the target, each in an organization of its own.
	changes := map[string]func(org, dev uuid.UUID, p *person){
		"disabled user":   func(_, _ uuid.UUID, p *person) { n.exec(`UPDATE users SET status = 'disabled' WHERE id = $1`, p.id) },
		"revoked session": func(_, _ uuid.UUID, p *person) { n.exec(`UPDATE sessions SET revoked_at = now() WHERE id = $1`, p.web) },
		"capability gone": func(_, dev uuid.UUID, _ *person) {
			n.exec(`UPDATE devices SET agent_accepts = '{}' WHERE id = $1`, dev)
		},
		"device moved": func(_, dev uuid.UUID, _ *person) {
			n.exec(`UPDATE devices SET organization_id = $2, site_id = $3 WHERE id = $1`, dev, n.org2, n.siteO2)
		},
		"native_enabled off": func(org, _ uuid.UUID, _ *person) {
			n.exec(`INSERT INTO rdp_org_settings (organization_id, native_enabled) VALUES ($1, false)`, org)
		},
	}
	for name, change := range changes {
		org, _, dev, p := n.fresh("misuse-" + strings.ReplaceAll(name, " ", "-"))
		r := n.mustMint(p, dev)
		change(org, dev, p)
		check(name, tokenOf(t, r), "", nil)
		if !waitFor(5*time.Second, func() bool { st, _ := n.rowState(r.SessionID); return st == "closed" }) {
			st, _ := n.rowState(r.SessionID)
			t.Errorf("%s: the row is %q after the refusal", name, st)
		}
	}

	// The client's view: one answer, whatever the reason.
	if len(refused) < 6 {
		t.Fatalf("only %d cases ran", len(refused))
	}
	for _, r := range refused {
		t.Logf("%-20s %s", r.name, r.transcript)
	}
	// The client's view has three answers and no more: a token the gateway cannot read (refused at the create), a target that is
	// gone (the device moved, the capability gone), and "not allowed" for everything about the token and the person: unknown,
	// expired, used, ended, a disabled user, a revoked sign-in, a switch off. The last group is the one a guesser could learn from.
	group := func(name string) string {
		switch {
		case strings.HasPrefix(name, "malformed"):
			return "malformed"
		case name == "capability gone" || name == "device moved":
			return "target"
		}
		return "token and person"
	}
	first := map[string]result{}
	for _, r := range refused {
		g := group(r.name)
		if f, ok := first[g]; !ok {
			first[g] = r
		} else if f.transcript != r.transcript {
			t.Errorf("%q is answered %q but %q %q: the answer tells the client the reason", r.name, r.transcript, f.name, f.transcript)
		}
	}
	// And nothing was ever started on a device by any of them.
	if _, ok := n.jobs.last(hvaccess.ActionRemoteRDPRelayOpen); ok {
		t.Error("a refused token started the agent")
	}
}

// dumpEverything is the text of every row of every table of the database and the server's log: the places a secret could be left.
func (n *nenv) dumpEverything() string {
	n.t.Helper()
	var sb strings.Builder
	sb.WriteString(n.logs.String())
	if err := n.db.ReadTx(n.ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(n.ctx, `SELECT table_name FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE'`)
		if err != nil {
			return err
		}
		var tables []string
		for rows.Next() {
			var s string
			if err := rows.Scan(&s); err != nil {
				return err
			}
			tables = append(tables, s)
		}
		rows.Close()
		for _, tb := range tables {
			var s string
			// A table this role may not read is skipped; the savepoint keeps the transaction usable after the refusal.
			_, _ = tx.Exec(n.ctx, `SAVEPOINT dump`)
			if err := tx.QueryRow(n.ctx, fmt.Sprintf(`SELECT coalesce(string_agg(t::text, ' '), '') FROM public.%q t`, tb)).Scan(&s); err != nil {
				_, _ = tx.Exec(n.ctx, `ROLLBACK TO SAVEPOINT dump`)
				continue
			}
			sb.WriteString(s)
		}
		return nil
	}); err != nil {
		n.t.Fatal(err)
	}
	return sb.String()
}

// The gateway token and the console account's password never appear in the log, the audit, the rows after use, an error or a
// panic's text.
func TestRdgwSecretsNeverLeak(t *testing.T) {
	n := newNative(t)
	_, srv := n.edgeServer()

	// A whole session through the edge (the token is spent), then everything is searched.
	res := n.mustMint(n.admin, n.dev)
	token := tokenOf(t, res)
	n.replay("M-1.jsonl", res, n.dev, hvaccess.ActionRemoteRDPRelayOpen)
	// Wrong and spent tokens: their errors and denials must not repeat the token either.
	var texts []string
	for _, tok := range []string{token, "ergw1_" + strings.Repeat("C", 43)} {
		_, err := n.redeem(tok)
		if err == nil {
			t.Fatal("redeemed")
		}
		texts = append(texts, err.Error(), fmt.Sprintf("%v %+v %#v", err, err, err))
	}
	// A refused tunnel at the edge: the HTTP answer and the protocol answer carry nothing of it.
	n.svc.native.armed.reset()
	n.mustMint(n.admin, n.dev)
	n.tunnelAnswer(srv, loadCaptured(t, "M-1.jsonl"), token) //nolint:errcheck // the answer is not the point
	for _, s := range texts {
		if strings.Contains(s, token) {
			t.Errorf("an error repeats the token: %q", s)
		}
	}
	all := n.dumpEverything()
	if strings.Contains(all, token) {
		t.Error("the gateway token is in the log, the audit or a row after its use")
	}

	// The password: a console with a temporary account (the same flow as TestNativeConsoleTemporaryAccount), then every table.
	type out struct {
		res *NativeResult
		err error
	}
	got := make(chan out, 1)
	go func() {
		r, err := n.svc.Download(n.ctx, n.admin.caller, DownloadInput{Host: n.host, VMID: n.vm, WebSession: n.admin.web, Kind: hvaccess.KindConsole, Temporary: true})
		got <- out{r, err}
	}()
	var job startedJob
	for i := 0; i < 200; i++ {
		var ok bool
		if job, ok = n.jobs.last(hvaccess.ActionRelayOpen); ok {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	var rp relayParams
	if err := json.Unmarshal(job.params, &rp); err != nil {
		t.Fatal(err)
	}
	n.as(n.admin)
	n.mu.Lock()
	n.device = n.host
	n.mu.Unlock()
	agent, resp, err := n.dialAgent(uuid.MustParse(rp.SessionID), rp.Token, true)
	closeBody(resp)
	if err != nil {
		t.Fatal(err)
	}
	agent.account(t, tmpUser, tmpPass)
	agent.control(t, hvaccess.ControlFrame{T: hvaccess.ControlReady})
	o := <-got
	if o.err != nil {
		t.Fatal(o.err)
	}
	consoleToken := tokenOf(t, o.res)
	if o.res.Account != tmpUser || string(o.res.Password) != tmpPass {
		t.Fatalf("the account the agent made was not returned")
	}
	o.res.Zero()
	n.svc.endByID(n.ctx, o.res.SessionID, hvaccess.CloseOperatorEnded)
	all = n.dumpEverything()
	for name, secret := range map[string]string{"the console's token": consoleToken, "the account's password": tmpPass} {
		if strings.Contains(all, secret) {
			t.Errorf("%s is in the log, the audit or a row after use", name)
		}
	}

	// A panic's text: the types that hold the password print as stars whatever the verb, so a recovered panic, a %v in an error or
	// a structured log line cannot carry it.
	pw := hvaccess.Secret(tmpPass)
	for _, v := range []any{pw, &pw, []hvaccess.Secret{pw}, map[string]hvaccess.Secret{"p": pw}, struct{ P hvaccess.Secret }{pw}} {
		s := fmt.Sprintf("%v|%+v|%#v|%s|%q", v, v, v, v, v)
		if strings.Contains(s, tmpPass) {
			t.Errorf("a formatted %T shows the password: %s", v, s)
		}
		b := mustJSON(t, v)
		if bytes.Contains(b, []byte(tmpPass)) {
			t.Errorf("a marshalled %T shows the password", v)
		}
	}
	func() {
		defer func() {
			r := recover()
			if s := fmt.Sprint(r); strings.Contains(s, tmpPass) {
				t.Errorf("a panic with the password prints it: %s", s)
			}
		}()
		panic(pw)
	}()
	// The HTTP view: the gateway answers an unknown path with an empty 404, not an echo of what was asked.
	req, _ := http.NewRequest(http.MethodGet, srv.URL+"/remoteDesktopGateway/?token="+token, nil)
	req.Host = n.gateway
	if resp, err := http.DefaultClient.Do(req); err == nil {
		b := new(bytes.Buffer)
		_, _ = b.ReadFrom(resp.Body)
		_ = resp.Body.Close()
		if strings.Contains(b.String(), token) {
			t.Error("the answer echoes the token")
		}
	}
}
