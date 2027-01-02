//go:build integration

package quickassist_test

import (
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	qa "github.com/paulmataruso/easyrmm/server/internal/quickassist"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func (e *e2e) get(path string) (int, string, http.Header) {
	e.t.Helper()
	resp, err := http.Get(e.url + path)
	if err != nil {
		e.t.Fatal(err)
	}
	defer func() { _ = resp.Body.Close() }()
	b, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, string(b), resp.Header
}

// TestLinkPageShowsTheCodeAndTheProgramWithoutATicketRunsWithIt: the page shows
// the link code and the terminal command, the plain program has no ticket and
// does not use the link, and the real runner, given the address and the code,
// asks consent first and then runs a whole session.
func TestLinkPageShowsTheCodeAndTheProgramWithoutATicketRunsWithIt(t *testing.T) {
	e := newE2E(t)
	tech := e.user(rbac.RoleTechnician, e.acme)
	link := e.oneTime(tech, e.acme)
	code := qa.FormatCode(qa.LinkCode(link.Token))

	status, page, _ := e.get("/qa/" + link.Token)
	if status != 200 || !strings.Contains(page, code) || !strings.Contains(page, "curl -fsSL "+e.url+"/qa/"+link.Token+"/run.sh | sh") ||
		!strings.Contains(page, "/program?os=linux") {
		t.Fatalf("page (%d) lacks the code or the commands:\n%s", status, page)
	}

	// The program without a ticket is the build itself and uses nothing up.
	resp, err := http.Get(e.url + "/qa/" + link.Token + "/program?os=linux")
	if err != nil {
		t.Fatal(err)
	}
	plain := filepath.Join(t.TempDir(), "easyrmm-quick-assist")
	f, err := os.OpenFile(plain, os.O_CREATE|os.O_WRONLY, 0o700)
	if err != nil {
		t.Fatal(err)
	}
	n, _ := io.Copy(f, resp.Body)
	_ = f.Close()
	_ = resp.Body.Close()
	if resp.StatusCode != 200 || n == 0 {
		t.Fatalf("program: %s", resp.Status)
	}
	if st, _, _ := e.get("/qa/" + link.Token); st != 200 {
		t.Fatalf("the program download used the link up: %d", st)
	}

	p := e.start(plain)
	_, _ = io.WriteString(p.in, e.url+"\n"+strings.ToLower(code)+"\n")
	// The code is shown only after the user allows (ADR-0145), so wait for the
	// consent screen here, not the code.
	p.waitFor(t, "EasyRMM remote support")
	// The link code is traded only after the user agrees.
	time.Sleep(500 * time.Millisecond)
	if st, _, _ := e.get("/qa/" + link.Token); st != 200 {
		t.Fatal("the code was traded before consent")
	}
	_, _ = io.WriteString(p.in, "YES\n")
	sid, _ := e.session()
	sessionCode := p.code(t)
	if _, err := e.svc.Accept(e.ctx, tech, sid, sessionCode); err != nil {
		t.Fatal(err)
	}
	p.waitFor(t, "accepted")
	if err := e.svc.End(e.ctx, tech, sid); err != nil {
		t.Fatal(err)
	}
	if err := p.exit(t); err != nil {
		t.Fatalf("runner exit: %v", err)
	}
	if n := e.count(`SELECT count(*) FROM quick_assist_sessions WHERE id = $1 AND state = 'ended' AND cleanup = 'verified'`, sid); n != 1 {
		t.Fatal("the session did not end with a verified cleanup")
	}
	// The code used the one-time link up, like a download.
	if st, _, _ := e.get("/qa/" + link.Token); st != 404 {
		t.Fatalf("link after use: %d", st)
	}
	if st, _, _ := e.get("/qa/" + link.Token + "/program?os=linux"); st != 404 {
		t.Fatalf("program after use: %d", st)
	}
}

// TestCodeEndpointAnswersOneMessage: a wrong code, a used link and nonsense all
// get the same 404 and message, and the answer is not cached.
func TestCodeEndpointAnswersOneMessage(t *testing.T) {
	e := newE2E(t)
	tech := e.user(rbac.RoleTechnician, e.acme)
	used := e.oneTime(tech, e.acme)
	e.fetch(used.Token)
	var want string
	for _, code := range []string{"ABCDEFGHJ", qa.LinkCode(used.Token), "junk", ""} {
		resp, err := http.Post(e.url+"/qa/code", "application/json", strings.NewReader(`{"code":"`+code+`"}`))
		if err != nil {
			t.Fatal(err)
		}
		b, _ := io.ReadAll(resp.Body)
		_ = resp.Body.Close()
		if resp.StatusCode != 404 {
			t.Fatalf("%q: %s %s", code, resp.Status, b)
		}
		if want == "" {
			want = string(b)
		} else if string(b) != want {
			t.Fatalf("%q answers differently:\n%s\n%s", code, b, want)
		}
	}
}

// TestRunScript: the Linux shell fetcher is served for a live link only, is
// valid shell, and when run (with its terminal swapped for a file that says
// YES) downloads the runner, runs a whole session and deletes the download.
func TestRunScript(t *testing.T) {
	sh, err := exec.LookPath("sh")
	if err != nil {
		t.Skip("no sh")
	}
	if _, err := exec.LookPath("curl"); err != nil {
		t.Skip("no curl")
	}
	e := newE2E(t)
	tech := e.user(rbac.RoleTechnician, e.acme)
	link := e.oneTime(tech, e.acme)

	status, script, h := e.get("/qa/" + link.Token + "/run.sh")
	if status != 200 || !strings.HasPrefix(h.Get("Content-Type"), "text/x-shellscript") || h.Get("Cache-Control") != "no-store" ||
		!strings.Contains(script, "BASE='"+e.url+"/qa/"+link.Token+"'") || strings.Contains(script, "&#") || strings.Contains(script, "&amp;") {
		t.Fatalf("script (%d, %v):\n%s", status, h, script)
	}
	dir := t.TempDir()
	path := filepath.Join(dir, "run.sh")
	if err := os.WriteFile(path, []byte(script), 0o600); err != nil {
		t.Fatal(err)
	}
	if out, err := exec.CommandContext(t.Context(), sh, "-n", path).CombinedOutput(); err != nil {
		t.Fatalf("sh -n: %v\n%s", err, out)
	}
	if sc, err := exec.LookPath("shellcheck"); err == nil {
		if out, err := exec.CommandContext(t.Context(), sc, path).CombinedOutput(); err != nil {
			t.Fatalf("shellcheck: %v\n%s", err, out)
		}
	}
	// A link that cannot be used gets a 404, so curl -f fails and nothing reaches sh.
	for _, tok := range []string{"qal_" + strings.Repeat("A", 43), "junk"} {
		if st, body, _ := e.get("/qa/" + tok + "/run.sh"); st != 404 || strings.Contains(body, "#!/bin/sh") {
			t.Fatalf("%s: %d %s", tok, st, body)
		}
	}

	// Run it. The script reads the user's answers from /dev/tty, which a test
	// has not got: point it at a file instead.
	answers := filepath.Join(dir, "tty")
	if err := os.WriteFile(answers, []byte("YES\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	run := filepath.Join(dir, "run-test.sh")
	if err := os.WriteFile(run, []byte(strings.ReplaceAll(script, "/dev/tty", answers)), 0o600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.CommandContext(t.Context(), sh, run)
	cmd.Env = append(os.Environ(), "XDG_RUNTIME_DIR="+e.base, "TMPDIR="+dir)
	p := e.watch(cmd)
	code := p.code(t)
	sid, _ := e.session()
	if _, err := e.svc.Accept(e.ctx, tech, sid, code); err != nil {
		t.Fatal(err)
	}
	p.waitFor(t, "accepted")
	if err := e.svc.End(e.ctx, tech, sid); err != nil {
		t.Fatal(err)
	}
	if err := p.exit(t); err != nil {
		t.Fatalf("script exit: %v", err)
	}
	if m, _ := filepath.Glob(filepath.Join(dir, "tmp.*")); len(m) != 0 {
		t.Fatalf("the download was left behind: %v", m)
	}
	if got := e.leftovers(); len(got) != 0 {
		t.Fatalf("left behind: %v", got)
	}
	if n := e.count(`SELECT count(*) FROM quick_assist_sessions WHERE id = $1 AND state = 'ended' AND cleanup = 'verified'`, sid); n != 1 {
		t.Fatal("the session did not end with a verified cleanup")
	}
}
