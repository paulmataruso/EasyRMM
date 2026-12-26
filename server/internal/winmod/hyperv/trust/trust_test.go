package trust

import (
	"os"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/core"
)

// ADR-0115 section 9: tier, permission and typed subject of each action. The grant is tier 3 (typed name and step-up), and
// both trust changes need hyperv.trust, which only organization administrators hold.
func TestCatalogueTable(t *testing.T) {
	c, err := winmod.NewCatalog(append(core.Actions(), Actions()...)...)
	if err != nil {
		t.Fatal(err)
	}
	type row struct {
		perm                   rbac.Permission
		confirm, stepUp, gated bool
	}
	want := map[string]row{
		"host_trust_status":   {perm: rbac.PermHyperVView},
		"host_trust_grant":    {rbac.PermHyperVTrust, true, true, true},
		"host_trust_revoke":   {rbac.PermHyperVTrust, true, false, true},
		"migration_configure": {rbac.PermHyperVManage, true, false, false},
	}
	if len(Actions()) != len(want) {
		t.Errorf("%d actions", len(Actions()))
	}
	for name, w := range want {
		a, ok := c.Lookup("hyperv." + name)
		if !ok {
			t.Fatalf("no action %s", name)
		}
		if a.Permission != w.perm || a.NeedsConfirm() != w.confirm || a.NeedsStepUp() != w.stepUp || a.Gated != w.gated || a.Operation != "" {
			t.Errorf("%s: %+v", name, a)
		}
		if w.confirm && (a.Subject != "device" || !a.SubjectIsDeviceName) {
			t.Errorf("%s: the typed name is the computer's", name)
		}
	}
}

func TestNetworkIsACIDR(t *testing.T) {
	for s, ok := range map[string]bool{
		"192.168.10.0/24": true, "10.0.0.0/8": true, "fd00:1::/64": true,
		"192.168.10.5/24": false, "192.168.10.0": false, "any": false, "192.168.10.0/33": false,
	} {
		if got := checkNetwork(s) == ""; got != ok {
			t.Errorf("%q accepted=%v", s, got)
		}
	}
}

func TestPeerFromStatus(t *testing.T) {
	p, ok := PeerFromStatus([]byte(`{"domainMember":true,"domain":"contoso.test","computerName":"HV1","computerSid":"S-1-5-21-1"}`))
	if !ok || p != (Peer{Name: "HV1", SID: "S-1-5-21-1", Domain: "contoso.test"}) {
		t.Errorf("%v %+v", ok, p)
	}
	for _, s := range []string{`{}`, `{"domainMember":true,"computerName":"HV1","computerSid":""}`, `{"domainMember":false,"computerName":"HV1","computerSid":"S"}`, `nope`} {
		if _, ok := PeerFromStatus([]byte(s)); ok {
			t.Errorf("%s gave a peer", s)
		}
	}
}

// A status as a lab host answered it (names scrubbed): a deferred grant past its time and one that was ended.
func TestStatusDecodes(t *testing.T) {
	data, err := os.ReadFile("testdata/host_trust_status.json")
	if err != nil {
		t.Fatal(err)
	}
	a := Actions()[0]
	if _, err := a.Decode(data); err != nil {
		t.Fatal(err)
	}
	if p, ok := PeerFromStatus(data); !ok || p.Name != "HV2" || p.Domain != "contoso.test" {
		t.Errorf("%v %+v", ok, p)
	}
}
