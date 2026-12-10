//go:build integration

package hypervapi

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"strings"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv/relay"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// A VM's native console is the relay's route with front "native": the answer is the signed file for the operator's own app, with
// no ticket, and a typed account is refused (the app asks for it). It needs no guacd and no remote access.
func TestRelayRoutesNativeFront(t *testing.T) {
	f := newRelayFixture(t)
	f.svc.WithNative(relay.NativeConfig{Gateway: func(context.Context) (string, string) { return "rmm.example.org", "" }})
	open := "/api/v1/hyperv/hosts/" + f.host.String() + "/vms/" + f.vm + "/sessions"
	// The token is bound to a real web session: the fixture's resolver made one up, so it gets a row.
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(f.ctx, `INSERT INTO sessions (id, token_hash, user_id, state, idle_expires_at, expires_at) VALUES ($1, $2, $3, 'active', now() + interval '1 hour', now() + interval '8 hours')`,
			f.res.session, []byte("0123456789abcdef0123456789abcdef"), f.res.user.ID)
		return err
	}); err != nil {
		t.Fatal(err)
	}

	w := f.do("POST", open, `{"kind":"console","front":"native"}`)
	if w.Code != http.StatusCreated || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("native console: %d %v %s", w.Code, w.Header(), w.Body)
	}
	var got map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	b64, _ := got["rdpFile"].(string)
	raw, _ := base64.StdEncoding.DecodeString(b64)
	file := relay.FileText(raw)
	if !strings.Contains(file, "pcb:s:"+f.vm+"\r\n") || !strings.Contains(file, "gatewayhostname:s:rmm.example.org\r\n") || got["ticket"] != nil || got["streamPath"] != nil || got["password"] != nil {
		t.Errorf("answer %s", w.Body)
	}
	if len(f.jobs.all()) != 0 {
		t.Error("a job started at the download: the agent is told at the tunnel")
	}
	for name, body := range map[string]string{
		"typed account": `{"kind":"console","front":"native","credential":{"username":"x","password":"y"}}`,
		"saved account": `{"kind":"console","front":"native","credential":{"savedId":"3f2c1d00-1111-4222-8333-444455556666"}}`,
	} {
		if w := f.do("POST", open, body); w.Code != http.StatusUnprocessableEntity {
			t.Errorf("%s: %d %s", name, w.Code, w.Body)
		}
	}
	f.res.noStepUp = true
	if w := f.do("POST", open, `{"kind":"console","front":"native"}`); w.Code != http.StatusUnauthorized {
		t.Errorf("no step-up: %d", w.Code)
	}
	f.res.noStepUp = false
	// The server refuses a guest address it has no fresh console_info for: the host has just told it the VM's addresses.
	key, err := winmod.ParamsKey([]byte(`{"vmId":"` + f.vm + `"}`))
	if err != nil {
		t.Fatal(err)
	}
	facts, _ := json.Marshal(map[string]any{"addresses": []string{"172.16.0.85"}, "guestAddresses": []string{"10.1.2.3"}})
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(f.ctx, `INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, data) VALUES ($1, 'hyperv', 'hyperv.console_info', $2, now(), $3)`, f.host, key, facts)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	if w := f.do("POST", open, `{"kind":"guest_rdp","front":"native","address":"10.1.2.3"}`); w.Code != http.StatusCreated {
		t.Errorf("native guest RDP: %d %s", w.Code, w.Body)
	}
	// With saved credentials wired, the console flag route is there.
	if w := f.do("PUT", "/api/v1/devices/"+f.host.String()+"/rdp-credentials/3f2c1d00-1111-4222-8333-444455556666/vm-console", `{"allowed":true}`); w.Code != http.StatusNoContent {
		t.Errorf("flag with credentials: %d", w.Code)
	}
}
