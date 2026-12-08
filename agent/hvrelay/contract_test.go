package hvrelay

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// The parameters the server sends are the golden files of internal/hvaccess/testdata. The server's own test
// (server/internal/hyperv/relay/params_test.go) proves it builds exactly these and that the action's schema accepts them;
// this one proves the agent's real parser takes them. rc.30 sent a relative stream path the server's own schema refused
// and every test passed, because each side tested its own invention.
func TestServerParamsGolden(t *testing.T) {
	e := winEnv(t, nil)
	for _, name := range []string{"relay_open_console.json", "relay_open_guest_rdp.json", "relay_open_console_temp.json"} {
		b, err := os.ReadFile(filepath.Join("..", "..", "internal", "hvaccess", "testdata", name))
		if err != nil {
			t.Fatal(err)
		}
		var p hvaccess.RelayOpenParams
		if !decode(b, &p) {
			t.Fatalf("%s: the agent's strict decoder refuses the server's parameters", name)
		}
		if _, r := e.m.validate(p); r != nil {
			t.Errorf("%s: the agent refuses the server's parameters: %s", name, r.Code)
		}
		if !streamPath.MatchString(pathOf(p.StreamURL)) {
			t.Errorf("%s: stream path %q", name, p.StreamURL)
		}
	}
	b, err := os.ReadFile(filepath.Join("..", "..", "internal", "hvaccess", "testdata", "relay_close.json"))
	if err != nil {
		t.Fatal(err)
	}
	var c hvaccess.RelayCloseParams
	if !decode(b, &c) || !sessionPattern.MatchString(c.SessionID) {
		t.Fatal("relay_close parameters")
	}
	// Through the handler too: close of a session that is not open is ok, as the server expects.
	if out := e.m.CloseHandler()(context.Background(), b); !strings.Contains(out, `"ok":true`) {
		t.Fatal(out)
	}
}
