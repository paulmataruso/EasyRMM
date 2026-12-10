package remote

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

const (
	session = "3f2c1d00-1111-4222-8333-444455556666"
	stream  = "/api/agent/v1/hyperv/relay/" + session
)

func catalog(t *testing.T) *winmod.Catalog {
	t.Helper()
	c, err := winmod.NewCatalog(Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// The two actions are native, quick, in the remote module (which has no toggle), and need device.remote_desktop.
func TestActions(t *testing.T) {
	c := catalog(t)
	for _, name := range hvaccess.DeviceRDPActions {
		a, ok := c.Lookup(name)
		if !ok {
			t.Fatalf("no %s", name)
		}
		if a.Module != modules.Remote || !a.IsNative() || !a.Quick || a.Permission != rbac.PermRemoteDesktop || a.Native != name {
			t.Errorf("%s: %+v", name, a)
		}
	}
	if !modules.Known(modules.Remote) {
		t.Error("the framework does not know the remote module")
	}
	for _, m := range modules.Catalog {
		if m.Module == modules.Remote {
			t.Error("the remote module is in the toggle catalog")
		}
	}
}

// What the agent's action takes: the session, the stream and the token, and nothing that names a target.
func TestOpenParameters(t *testing.T) {
	a, _ := catalog(t).Lookup(hvaccess.ActionRemoteRDPRelayOpen)
	token := strings.Repeat("a", 43)
	ok := `{"sessionId":"` + session + `","streamUrl":"` + stream + `","token":"` + token + `"}`
	chk, err := a.Validate([]byte(ok))
	if err != nil {
		t.Fatal(err)
	}
	if _, secret := chk.Secrets["token"]; !secret {
		t.Error("the token is not sealed as a secret")
	}
	for name, bad := range map[string]string{
		"a VM":        `{"sessionId":"` + session + `","streamUrl":"` + stream + `","token":"` + token + `","vmId":"` + session + `"}`,
		"an address":  `{"sessionId":"` + session + `","streamUrl":"` + stream + `","token":"` + token + `","address":"10.0.0.1"}`,
		"a port":      `{"sessionId":"` + session + `","streamUrl":"` + stream + `","token":"` + token + `","port":22}`,
		"a host":      `{"sessionId":"` + session + `","streamUrl":"https://evil.example` + stream + `","token":"` + token + `"}`,
		"no token":    `{"sessionId":"` + session + `","streamUrl":"` + stream + `"}`,
		"short token": `{"sessionId":"` + session + `","streamUrl":"` + stream + `","token":"x"}`,
		"no session":  `{"streamUrl":"` + stream + `","token":"` + token + `"}`,
		"upper case":  `{"sessionId":"` + session + `","streamUrl":"` + strings.ToUpper(stream) + `","token":"` + token + `"}`,
	} {
		if _, err := a.Validate([]byte(bad)); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
	cl, _ := catalog(t).Lookup(hvaccess.ActionRemoteRDPRelayClose)
	if _, err := cl.Validate([]byte(`{"sessionId":"` + session + `"}`)); err != nil {
		t.Error(err)
	}
	if _, err := cl.Validate([]byte(`{"sessionId":"x"}`)); err == nil {
		t.Error("a bad session ID")
	}
}
