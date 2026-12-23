package trmmimport

import (
	"context"
	"errors"
	"go/ast"
	"go/parser"
	"go/token"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
)

// adrCalls reads the calls of ADR-0123's table in section 1.
func adrCalls(t *testing.T) []string {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("..", "..", "..", "docs", "architecture", "adr", "0123-importing-from-tacticalrmm.md"))
	if err != nil {
		t.Fatal(err)
	}
	text := string(b)
	start := strings.Index(text, "### 1. What EasyRMM does to TRMM")
	end := strings.Index(text, "### 2. Who may import")
	if start < 0 || end < start {
		t.Fatal("ADR-0123 has no section 1")
	}
	row := regexp.MustCompile("(?m)^\\s*\\| `([A-Z]+ [^`]+)` \\|")
	var out []string
	for _, m := range row.FindAllStringSubmatch(text[start:end], -1) {
		out = append(out, m[1])
	}
	if len(out) == 0 {
		t.Fatal("ADR-0123's table of calls was not found")
	}
	return out
}

// TestCallsMatchTheADR: the calls the client can make are exactly ADR-0123's
// table, and every pattern the transport lets through is one of them.
func TestCallsMatchTheADR(t *testing.T) {
	adr := adrCalls(t)
	if !slices.Equal(adr, CallList) {
		t.Fatalf("the client's calls are not ADR-0123's table:\n client %q\n ADR    %q", CallList, adr)
	}
	if len(allowedCalls) != len(CallList) {
		t.Fatalf("%d patterns for %d calls", len(allowedCalls), len(CallList))
	}
	// Each pattern accepts its call, written with sample values.
	sample := strings.NewReplacer("<id>", "11", "<agent_id>", agentID(1))
	for i, c := range CallList {
		method, target, _ := strings.Cut(sample.Replace(c), " ")
		if !allowedCalls[i].MatchString(method + " " + target) {
			t.Errorf("pattern %d does not accept %q", i, c)
		}
	}
}

// TestEveryCallTheClientCanBuild lists every request the package can build: a
// call is built only by the constructors in calls.go, and each one's request
// is a call of the list. Adding a constructor, building a call anywhere else,
// or making a request outside Client.do fails here until the ADR's table and
// this list are updated.
func TestEveryCallTheClientCanBuild(t *testing.T) {
	want := map[string]string{
		"callDashInfo":   "GET /core/dashinfo/",
		"callClients":    "GET /clients/",
		"callSites":      "GET /clients/sites/",
		"callSiteAgents": "GET /agents/?site=<id>&detail=true",
		"callAgent":      "GET /agents/<agent_id>/",
		"callRunScript":  "POST /scripts/<agent_id>/test/",
	}
	built := map[string]call{}
	built["callDashInfo"] = callDashInfo()
	built["callClients"] = callClients()
	built["callSites"] = callSites()
	c, err := callSiteAgents(11)
	if err != nil {
		t.Fatal(err)
	}
	built["callSiteAgents"] = c
	if c, err = callAgent(agentID(1)); err != nil {
		t.Fatal(err)
	}
	built["callAgent"] = c
	if c, err = callRunScript(agentID(1)); err != nil {
		t.Fatal(err)
	}
	built["callRunScript"] = c
	var listed []string
	for name, c := range built {
		if !allowed(c.method, c.target) {
			t.Errorf("%s builds %s %s, which the transport refuses", name, c.method, c.target)
		}
		listed = append(listed, want[name])
	}
	slices.Sort(listed)
	adr := slices.Clone(CallList)
	slices.Sort(adr)
	if !slices.Equal(listed, adr) {
		t.Errorf("the constructors make %q, the list is %q", listed, adr)
	}

	// The source: which functions build a call, and who makes requests.
	fset := token.NewFileSet()
	files, err := filepath.Glob("*.go")
	if err != nil {
		t.Fatal(err)
	}
	var makers []string
	for _, file := range files {
		if strings.HasSuffix(file, "_test.go") {
			continue
		}
		f, err := parser.ParseFile(fset, file, nil, 0)
		if err != nil {
			t.Fatal(err)
		}
		for _, d := range f.Decls {
			fn, ok := d.(*ast.FuncDecl)
			if !ok {
				continue
			}
			ast.Inspect(fn, func(n ast.Node) bool {
				switch x := n.(type) {
				case *ast.CompositeLit:
					if id, ok := x.Type.(*ast.Ident); ok && id.Name == "call" && len(x.Elts) > 0 {
						if file != "calls.go" {
							t.Errorf("%s: %s builds a call outside calls.go", fset.Position(x.Pos()), fn.Name.Name)
						}
						makers = append(makers, fn.Name.Name)
					}
				case *ast.SelectorExpr:
					if pkg, ok := x.X.(*ast.Ident); ok && pkg.Name == "http" && strings.HasPrefix(x.Sel.Name, "NewRequest") &&
						(file != "client.go" || fn.Name.Name != "do") {
						t.Errorf("%s: %s makes a request outside Client.do", fset.Position(x.Pos()), fn.Name.Name)
					}
					if x.Sel.Name == "MethodDelete" || x.Sel.Name == "MethodPut" || x.Sel.Name == "MethodPatch" {
						t.Errorf("%s: %s names %s", fset.Position(x.Pos()), fn.Name.Name, x.Sel.Name)
					}
				case *ast.BasicLit:
					if x.Kind == token.STRING && strings.Contains(x.Value, "/api/v3/") {
						t.Errorf("%s: %s names /api/v3/", fset.Position(x.Pos()), fn.Name.Name)
					}
				}
				return true
			})
		}
	}
	slices.Sort(makers)
	makers = slices.Compact(makers)
	var names []string
	for name := range want {
		names = append(names, name)
	}
	slices.Sort(names)
	if !slices.Equal(makers, names) {
		t.Errorf("calls are built by %q; the list knows %q", makers, names)
	}
}

func TestAllowedRefusesEverythingElse(t *testing.T) {
	id := agentID(1)
	for _, c := range []struct{ method, target string }{
		{http.MethodDelete, "/agents/" + id + "/"},
		{http.MethodPut, "/agents/" + id + "/"},
		{http.MethodPatch, "/agents/" + id + "/"},
		{http.MethodPost, "/agents/" + id + "/"},
		{http.MethodGet, "/agents/bulkrecovery/"},
		{http.MethodPost, "/agents/bulkrecovery/"},
		{http.MethodPost, "/agents/actions/bulk/"},
		{http.MethodGet, "/agents/" + id + "/cmd/"},
		{http.MethodPost, "/agents/" + id + "/cmd/"},
		{http.MethodPost, "/agents/" + id + "/runscript/"},
		{http.MethodGet, "/agents/" + id + "/history/"},
		{http.MethodGet, "/api/v3/checkin/"},
		{http.MethodGet, "/api/v3/" + id + "/"},
		{http.MethodGet, "/agents/"},
		{http.MethodGet, "/agents/?site=0&detail=true"},
		{http.MethodGet, "/agents/?site=11"},
		{http.MethodGet, "/agents/?site=11&detail=true&x=1"},
		{http.MethodGet, "/agents/?detail=true&site=11"},
		{http.MethodGet, "/agents/?site=-1&detail=true"},
		{http.MethodGet, "/clients/1/"},
		{http.MethodPost, "/clients/"},
		{http.MethodGet, "/core/dashinfo/?x=1"},
		{http.MethodGet, "/core/settings/"},
		{http.MethodGet, "/scripts/"},
		{http.MethodPost, "/scripts/" + id + "/test/?x=1"},
		{http.MethodGet, "/scripts/" + id + "/test/"},
		{http.MethodPost, "/scripts/short/test/"},
		{http.MethodGet, "/agents/" + id + "/../bulkrecovery/"},
		{http.MethodGet, "/agents/" + id + "/%2e%2e/"},
		{http.MethodGet, "/agents/" + strings.Repeat("a", 65) + "/"},
	} {
		if allowed(c.method, c.target) {
			t.Errorf("%s %s is allowed", c.method, c.target)
		}
	}
	for _, id := range []string{"bulkrecovery", "history", "", "a/b", strings.Repeat("a", 29), strings.Repeat("a", 65), strings.Repeat("a", 39) + "-"} {
		if ValidAgentID(id) {
			t.Errorf("%q is an agent ID", id)
		}
		if _, err := callAgent(id); !errors.Is(err, errBadCall) {
			t.Errorf("callAgent(%q): %v", id, err)
		}
		if _, err := callRunScript(id); !errors.Is(err, errBadCall) {
			t.Errorf("callRunScript(%q): %v", id, err)
		}
	}
	for _, site := range []int64{0, -1, 1e18} {
		if _, err := callSiteAgents(site); !errors.Is(err, errBadCall) {
			t.Errorf("callSiteAgents(%d): %v", site, err)
		}
	}
}

// nothing is a transport that fails the test: the guard must refuse first.
type nothing struct{ t *testing.T }

func (n nothing) RoundTrip(r *http.Request) (*http.Response, error) {
	n.t.Errorf("the guard let %s %s through", r.Method, r.URL)
	return nil, errors.New("not sent")
}

func TestGuardRefusesBeforeSending(t *testing.T) {
	g := &guard{next: nothing{t}, host: "example.com"}
	id := agentID(1)
	for _, c := range []struct{ method, url string }{
		{http.MethodGet, "http://example.com/core/dashinfo/"},
		{http.MethodGet, "https://other.example/core/dashinfo/"},
		{http.MethodGet, "https://example.com:8443/core/dashinfo/"},
		{http.MethodGet, "https://user:pass@example.com/core/dashinfo/"},
		{http.MethodGet, "https://example.com/core/dashinfo/#x"},
		{http.MethodDelete, "https://example.com/agents/" + id + "/"},
		{http.MethodPut, "https://example.com/agents/" + id + "/"},
		{http.MethodPatch, "https://example.com/agents/" + id + "/"},
		{http.MethodPost, "https://example.com/agents/bulkrecovery/"},
		{http.MethodGet, "https://example.com/api/v3/checkin/"},
		{http.MethodGet, "https://example.com/agents/" + id + "/../bulkrecovery/"},
	} {
		req, err := http.NewRequestWithContext(context.Background(), c.method, c.url, nil)
		if err != nil {
			t.Fatal(err)
		}
		resp, err := g.RoundTrip(req)
		if resp != nil {
			_ = resp.Body.Close()
		}
		if !errors.Is(err, errBadCall) {
			t.Errorf("%s %s: %v", c.method, c.url, err)
		}
	}
}

// TestDoRefusesACallOutsideTheList: Client.do itself refuses a call value that
// is not on the list, before anything is sent.
func TestDoRefusesACallOutsideTheList(t *testing.T) {
	f := newFakeTRMM(t)
	cl := f.client(t, fakeKey)
	for _, c := range []call{{}, {method: http.MethodDelete, target: "/agents/" + agentID(1) + "/"}, {method: http.MethodGet, target: "/agents/bulkrecovery/"}} {
		var out any
		if err := cl.do(context.Background(), c, nil, &out, maxSmall, ReadTimeout); !errors.Is(err, errBadCall) {
			t.Errorf("%+v: %v", c, err)
		}
	}
	if n := len(f.callList()); n != 0 {
		t.Errorf("the fake was called %d times", n)
	}
}
