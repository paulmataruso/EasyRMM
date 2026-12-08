package hvssh

import (
	"context"
	"errors"
	"strconv"
	"strings"

	"golang.org/x/crypto/ssh"
)

// guest is an open SSH connection to a virtual machine, and how it gets root there.
type guest struct {
	cl      *ssh.Client
	root    bool   // the account is root: nothing needs sudo
	nopass  bool   // sudo runs without a password
	sudoPw  []byte // the password sudo reads from standard input
	hasCurl bool
	// partial says the checks found part of the agents here (not enrolled and running): the install goes on and puts the rest in.
	partial bool
}

// agentIdentity is the agent's enrollment on a Linux machine (its state folder's agent.json).
const agentIdentity = "/var/lib/easyrmm-agent/agent.json"

// elevated is the command and standard input that run cmd as root. sudo reads its password from standard input (-S) and ignores any
// cached credential (-k), so it always reads exactly one line and the payload after it is the command's own. The password is
// never on a command line.
func (g *guest) elevated(cmd string, payload []byte) (string, []byte) {
	switch {
	case g.root:
		return cmd, append([]byte(nil), payload...)
	case g.nopass:
		return "sudo -n " + cmd, append([]byte(nil), payload...)
	}
	in := append(append([]byte(nil), g.sudoPw...), '\n')
	return "env LC_ALL=C sudo -k -S -p '' " + cmd, append(in, payload...)
}

// sudoFailure tells a wrong sudo password from an account that may not use sudo, by the text sudo writes with the C locale. It is
// the one place a message decides, and the container test runs both cases against real sudo.
func sudoFailure(stderr string) string {
	l := strings.ToLower(stderr)
	if strings.Contains(l, "incorrect password") || strings.Contains(l, "try again") || strings.Contains(l, "no password was provided") {
		return "sudo_password_wrong"
	}
	return "no_sudo"
}

// escalate finds how this account gets root, or the code that says it cannot.
func (g *guest) escalate(ctx context.Context) (string, error) {
	r, err := runIn(ctx, g.cl, "id -u", nil)
	if err != nil {
		return "", err
	}
	if strings.TrimSpace(r.out) == "0" {
		g.root = true
		return "", nil
	}
	r, err = runIn(ctx, g.cl, "sudo -n true", nil)
	if err != nil {
		return "", err
	}
	if r.status == 0 {
		g.nopass = true
		return "", nil
	}
	if len(g.sudoPw) == 0 {
		return "no_sudo", nil
	}
	cmd, in := g.elevated("true", nil)
	r, err = runIn(ctx, g.cl, cmd, in)
	if err != nil {
		return "", err
	}
	if r.status != 0 {
		return sudoFailure(r.errOut), nil
	}
	return "", nil
}

// checkIn is what the checks need of the install.
type checkIn struct {
	ServerURL string
	CurlPin   string
	// Reach says the guest's way to the server is tried too (the check does, the install's own run does not).
	Reach bool
	// Also are the other origins the installed agents will use (the patching engine, MeshCentral): each is looked up and reached from the
	// guest too, so a guest that cannot resolve a name the agents need later is refused before a token is made.
	Also []string
}

// red is a failed check: the step, the code and the address looked at.
type red struct{ step, code, address string }

// checks are the guest's checks before anything is written: root, systemd, no agent, a download tool, and (for the check) a way to the
// server. nil is green.
func (g *guest) checks(ctx context.Context, in checkIn) (*red, error) {
	code, err := g.escalate(ctx)
	if err != nil {
		return nil, err
	}
	if code != "" {
		return &red{step: "sudo", code: code}, nil
	}
	if r, err := runIn(ctx, g.cl, "test -d /run/systemd/system && command -v systemd-run >/dev/null 2>&1 && command -v sha256sum >/dev/null 2>&1", nil); err != nil {
		return nil, err
	} else if r.status != 0 {
		return &red{step: "system", code: "guest_not_supported"}, nil
	}
	// An agent that is installed, running and enrolled is already_installed. Anything less (the patch agent alone, a service that is not
	// running, a program or an identity with no service) is a partial install: it does not stop the install, which puts the rest in
	// (g.partial, which the answer carries as partially_installed).
	if r, err := runIn(ctx, g.cl, "systemctl is-active --quiet easyrmm-agent.service && test -s "+agentIdentity, nil); err != nil {
		return nil, err
	} else if r.status == 0 {
		return &red{step: "agent", code: "already_installed"}, nil
	}
	if r, err := runIn(ctx, g.cl, "systemctl cat easyrmm-agent.service >/dev/null 2>&1 || systemctl cat easypatch-agent.service >/dev/null 2>&1 || test -e /usr/local/bin/easyrmm-agent || test -e /opt/easypatch/easypatch-agent || test -e "+agentIdentity, nil); err != nil {
		return nil, err
	} else if r.status == 0 {
		g.partial = true
	}
	r, err := runIn(ctx, g.cl, "command -v curl >/dev/null 2>&1", nil)
	if err != nil {
		return nil, err
	}
	g.hasCurl = r.status == 0
	if !g.hasCurl {
		// A pin needs curl: wget cannot check a public key.
		if in.CurlPin != "" {
			return &red{step: "tools", code: "no_curl"}, nil
		}
		if r, err := runIn(ctx, g.cl, "command -v wget >/dev/null 2>&1", nil); err != nil {
			return nil, err
		} else if r.status != 0 {
			return &red{step: "tools", code: "no_curl"}, nil
		}
	}
	if !in.Reach {
		return nil, nil
	}
	if r, err := g.reach(ctx, in); err != nil || r != nil {
		return r, err
	}
	for _, u := range in.Also {
		if r, err := g.reachOrigin(ctx, u); err != nil || r != nil {
			return r, err
		}
	}
	return nil, nil
}

// reachOrigin tries one other origin the agents use: a name lookup and an HTTPS request with the guest's own trust (these are public
// names, not the server's pinned address). Any answer from the server, even an error page, means it is reached.
func (g *guest) reachOrigin(ctx context.Context, origin string) (*red, error) {
	var cmd string
	if g.hasCurl {
		cmd = "curl -sS -m 10 -o /dev/null '" + origin + "/'"
	} else {
		cmd = "wget -q -T 10 -t 1 -O /dev/null '" + origin + "/'"
	}
	r, err := runIn(ctx, g.cl, cmd, nil)
	if err != nil {
		return nil, err
	}
	if code := reachCode(g.hasCurl, r.status); code != "" {
		return &red{step: "other_server", code: code, address: serverHost(origin)}, nil
	}
	return nil, nil
}

// serverHost is the part of the address a person reads: the host and port.
func serverHost(url string) string { return cleanText(strings.TrimPrefix(url, "https://"), 280) }

// reach asks the server for its installer from the guest, and says why it could not.
func (g *guest) reach(ctx context.Context, in checkIn) (*red, error) {
	target := in.ServerURL + "/api/agent/v1/install.sh"
	var cmd string
	if g.hasCurl {
		pin := ""
		if in.CurlPin != "" {
			pin = " --insecure --pinnedpubkey '" + in.CurlPin + "'"
		}
		cmd = "curl -sS -m 10 -o /dev/null" + pin + " '" + target + "'"
	} else {
		cmd = "wget -q -T 10 -t 1 -O /dev/null '" + target + "'"
	}
	r, err := runIn(ctx, g.cl, cmd, nil)
	if err != nil {
		return nil, err
	}
	if code := reachCode(g.hasCurl, r.status); code != "" {
		return &red{step: "server", code: code, address: serverHost(in.ServerURL)}, nil
	}
	return nil, nil
}

// reachCode maps the exit status of curl or wget to the refusal code of the guest's way to the server, or "" when it is open. Both
// tools' statuses are documented; an unlisted failure is read as no route.
func reachCode(curl bool, status int) string {
	if status == 0 {
		return ""
	}
	if !curl {
		switch status {
		case 5:
			return "guest_tls_refused"
		case 8:
			return "" // the server answered with an error page: it is reachable
		}
		return "guest_no_route"
	}
	switch status {
	case 5:
		return "guest_proxy_required"
	case 6:
		return "guest_no_dns"
	case 35, 51, 53, 54, 58, 59, 60, 64, 66, 77, 80, 82, 83, 90, 91:
		return "guest_tls_refused"
	}
	return "guest_no_route"
}

// The names the install gives its files and units: all from the install ID's first eight characters.
func idEight(installID string) string { return installID[:8] }

func scriptPath(id8 string) string { return "/run/easyrmm-install-" + id8 + ".sh" }
func tokenPath(id8 string) string  { return "/run/easyrmm-install-" + id8 + ".tok" }
func unitName(id8 string) string   { return "easyrmm-install-" + id8 }

// installScript is the fixed script the transient unit runs. It reads the token from the file and deletes the file first, puts the
// token only in its own environment, downloads the server's documented install.sh (checking the server's public key when a pin
// is given) and runs it, then removes itself. The address and the pin are checked by their patterns before they reach it.
func installScript(id8, serverURL, curlPin string) []byte {
	var fetch string
	if curlPin != "" {
		fetch = `curl -fsSL --proto '=https' --insecure --pinnedpubkey '` + curlPin + `' -o "$T/install.sh" '` + serverURL + `/api/agent/v1/install.sh' || exit 72`
	} else {
		fetch = `if command -v curl >/dev/null 2>&1; then
	curl -fsSL --proto '=https' -o "$T/install.sh" '` + serverURL + `/api/agent/v1/install.sh' || exit 72
elif command -v wget >/dev/null 2>&1; then
	wget -q --https-only -O "$T/install.sh" '` + serverURL + `/api/agent/v1/install.sh' || exit 72
else
	exit 71
fi`
	}
	return []byte(`#!/bin/sh
# The EasyRMM agent install of Hyper-V install ` + id8 + `, started over SSH by the host.
set -u
TOK='` + tokenPath(id8) + `'
SELF='` + scriptPath(id8) + `'
T=""
cleanup() { rm -f "$TOK" "$SELF"; if [ -n "$T" ]; then rm -rf "$T"; fi; }
trap cleanup EXIT INT TERM
[ -r "$TOK" ] || { echo "easyrmm: the token file is not there" >&2; exit 70; }
EASYRMM_TOKEN="$(cat "$TOK")"
rm -f "$TOK"
export EASYRMM_TOKEN
T="$(mktemp -d)" || exit 73
` + fetch + `
sh "$T/install.sh"
`)
}

// writeRoot writes a file only root can read, from standard input, mode 0600, through the elevated command.
func (g *guest) writeRoot(ctx context.Context, path string, content []byte) error {
	cmd, in := g.elevated("sh -c 'umask 077; cat > "+path+"'", content)
	r, err := runIn(ctx, g.cl, cmd, in)
	if err != nil {
		return err
	}
	if r.status != 0 {
		return errWrite
	}
	return nil
}

var errWrite = errors.New("the file could not be written")

// removeInstallFiles removes the install's script, token and timer, as far as they are there.
func (g *guest) removeInstallFiles(ctx context.Context, id8 string) {
	cmd, in := g.elevated("rm -f "+tokenPath(id8)+" "+scriptPath(id8), nil)
	_, _ = runIn(ctx, g.cl, cmd, in)
}

// start writes the install's files and starts its unit. The order is the point: the script, a timer that removes both after 35
// minutes whatever happens, the token file last, the unit after it. A cut anywhere leaves no live token: before the token file
// there is none, and after it the unit reads and deletes it.
func (g *guest) start(ctx context.Context, id8, serverURL, curlPin string, token []byte) error {
	if err := g.writeRoot(ctx, scriptPath(id8), installScript(id8, serverURL, curlPin)); err != nil {
		return err
	}
	timer, in := g.elevated("systemd-run --unit "+unitName(id8)+"-clean --on-active=2100 /bin/sh -c 'rm -f "+tokenPath(id8)+" "+scriptPath(id8)+"'", nil)
	if r, err := runIn(ctx, g.cl, timer, in); err != nil || r.status != 0 {
		g.removeInstallFiles(ctx, id8)
		return errWrite
	}
	if err := g.writeRoot(ctx, tokenPath(id8), append(append([]byte(nil), token...), '\n')); err != nil {
		g.removeInstallFiles(ctx, id8)
		return err
	}
	unit, in := g.elevated("systemd-run --unit "+unitName(id8)+" --property=RuntimeMaxSec=1800 /bin/sh "+scriptPath(id8), nil)
	r, err := runIn(ctx, g.cl, unit, in)
	if err != nil || r.status != 0 {
		g.removeInstallFiles(ctx, id8)
		if err == nil {
			err = errWrite
		}
		return err
	}
	return nil
}

// cleanup removes only this install's leftovers: its unit and timer, their failed state, and its two files. It never touches the
// agent or its service, and the install ID names everything it removes.
func (g *guest) cleanup(ctx context.Context, id8 string) (int, error) {
	u := unitName(id8)
	script := `n=0; for u in ` + u + `.service ` + u + `-clean.timer ` + u + `-clean.service; do if systemctl is-active --quiet "$u" 2>/dev/null; then systemctl stop "$u" && n=$((n+1)); fi; systemctl reset-failed "$u" 2>/dev/null; done; for f in ` +
		tokenPath(id8) + ` ` + scriptPath(id8) + `; do if [ -e "$f" ]; then rm -f "$f"; n=$((n+1)); fi; done; echo "$n"`
	cmd, in := g.elevated("sh -c '"+script+"'", nil)
	r, err := runIn(ctx, g.cl, cmd, in)
	if err != nil {
		return 0, err
	}
	if r.status != 0 {
		return 0, errWrite
	}
	n, _ := strconv.Atoi(strings.TrimSpace(r.out))
	return n, nil
}
