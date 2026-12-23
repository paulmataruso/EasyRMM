//go:build integration

package relay

import (
	"context"
	"net/netip"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// A lost tunnel's file opens a session of its own; a live one and a deliberate end do not.
func TestNativeReconnect(t *testing.T) {
	n := newNative(t)
	res := n.mustMint(n.admin, n.dev)
	token := tokenOf(t, res)
	first, err := n.redeem(token)
	if err != nil {
		t.Fatal(err)
	}
	// Still live: one tunnel at a time, whether it cannot be asked yet or answers.
	_, err = n.redeem(token)
	denial(t, err, "used")
	first.ns.Watch(func(context.Context) bool { return true })
	_, err = n.redeem(token)
	denial(t, err, "used")

	first.Close(hvaccess.CloseClientLost, 0, 0)
	n.svc.native.armed.reset()
	if !n.svc.Armed(KeyFor(n.ip)) {
		t.Fatal("a lost tunnel leaves the gateway armed for its file")
	}
	elsewhere := netip.MustParseAddr("198.51.100.77")
	second, err := n.svc.Redeem(n.ctx, token, elsewhere, "mstsc")
	if err != nil {
		t.Fatal(err)
	}
	if second.ID() == first.ID() {
		t.Fatal("a reconnect is a session of its own")
	}
	var client, download string
	var mismatch bool
	if err := n.db.ReadTx(n.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(n.ctx, `SELECT client_address, coalesce(download_address, ''), address_mismatch FROM hyperv_relay_sessions WHERE id = $1`, second.ID()).Scan(&client, &download, &mismatch)
	}); err != nil {
		t.Fatal(err)
	}
	if client != elsewhere.String() || mismatch != (download != "" && download != client) {
		t.Errorf("client %q download %q mismatch %v", client, download, mismatch)
	}
	got := n.auditDetails(hvaccess.AuditRdgwTunnelReconnect)
	if len(got) != 1 || got[0]["sessionId"] != second.ID().String() || got[0]["previousSessionId"] != first.ID().String() || got[0]["clientAddress"] != elsewhere.String() {
		t.Errorf("the reconnect's audit row: %v", got)
	}
	list, err := n.svc.ListDevice(n.ctx, n.admin.caller, n.dev, 10)
	if err != nil || len(list) != 2 || list[0].ClientAddress == nil || *list[0].ClientAddress != elsewhere.String() {
		t.Errorf("the list carries the client's address: %v %+v", err, list)
	}

	// A tunnel that does not answer is dropped, and the file connects again.
	second.ns.Watch(func(context.Context) bool { return false })
	third, err := n.redeem(token)
	if err != nil {
		t.Fatal(err)
	}
	if st, why := n.rowState(second.ID()); st != "closed" || why != hvaccess.CloseClientLost {
		t.Errorf("the dead tunnel's row %s %s", st, why)
	}
	// The operator closes the app: the file is spent.
	third.Close(hvaccess.CloseClientClosed, 0, 0)
	n.svc.native.armed.reset()
	if n.svc.Armed(KeyFor(n.ip)) {
		t.Error("armed after a deliberate end")
	}
	_, err = n.redeem(token)
	denial(t, err, "used")
}

// Rights and the target are read again at a reconnect.
func TestNativeReconnectRefused(t *testing.T) {
	n := newNative(t)
	for name, c := range map[string]struct {
		change func(p *person, org string)
		want   string
	}{
		"rights removed": {func(p *person, _ string) {
			pr, err := rbac.NewPrincipal(p.id, nil)
			if err != nil {
				t.Fatal(err)
			}
			n.setPrincipal(p, pr)
		}, "rights_removed"},
		"web session revoked": {func(p *person, _ string) {
			n.exec(`UPDATE sessions SET revoked_at = now() WHERE id = $1`, p.web)
		}, "session_revoked"},
	} {
		t.Run(name, func(t *testing.T) {
			_, _, dev, p := n.fresh("reconnect-" + c.want)
			token := tokenOf(t, n.mustMint(p, dev))
			first, err := n.redeem(token)
			if err != nil {
				t.Fatal(err)
			}
			first.Close(hvaccess.CloseClientLost, 0, 0)
			c.change(p, "")
			_, err = n.redeem(token)
			denial(t, err, c.want)
			_, err = n.redeem(token)
			denial(t, err, "used")
		})
	}
}
