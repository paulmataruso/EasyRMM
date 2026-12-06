// Command sa8 is the S-A8 spike (Hyper-V access plan, 13.1): how an SSH client in Go hands a
// secret token and a sudo password to a Linux guest without a command line.
//
// It is a throw-away proof tool, not product code. It is built for Windows and run on the test
// Hyper-V host against the proof guest on the internal switch. It prints results only; the
// password and the token never appear in its output.
package main

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"flag"
	"fmt"
	"net"
	"os"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
)

var secrets []string

func scrub(s string) string {
	for _, v := range secrets {
		if v != "" {
			s = strings.ReplaceAll(s, v, "***")
		}
	}
	return s
}

func say(format string, a ...any) { fmt.Println(scrub(fmt.Sprintf(format, a...))) }

func dial(addr, user, pw string, cb ssh.HostKeyCallback) (*ssh.Client, error) {
	cfg := &ssh.ClientConfig{
		User:            user,
		Auth:            []ssh.AuthMethod{ssh.Password(pw)},
		HostKeyCallback: cb,
		Timeout:         10 * time.Second,
	}
	return ssh.Dial("tcp", addr, cfg)
}

func withLines(l ...string) []byte { return []byte(strings.Join(l, "\n") + "\n") }

func run(c *ssh.Client, cmd string, stdin []byte) (string, string, error) {
	s, err := c.NewSession()
	if err != nil {
		return "", "", err
	}
	defer s.Close()
	var o, e bytes.Buffer
	s.Stdout, s.Stderr = &o, &e
	if stdin != nil {
		s.Stdin = bytes.NewReader(stdin)
	}
	err = s.Run(cmd)
	return o.String(), e.String(), err
}

func main() {
	addr := flag.String("addr", "10.77.0.12:22", "guest ssh address")
	user := flag.String("user", "hvtest", "guest user")
	pwfile := flag.String("pwfile", "", "file holding the guest password")
	flag.Parse()
	raw, err := os.ReadFile(*pwfile)
	if err != nil {
		fmt.Println("pwfile:", err)
		os.Exit(2)
	}
	pw := strings.TrimSpace(string(raw))
	tb := make([]byte, 24)
	_, _ = rand.Read(tb)
	token := hex.EncodeToString(tb)
	secrets = []string{pw, token}

	// T1: unauthenticated probe captures the host key (the pin).
	var pinned ssh.PublicKey
	_, _ = ssh.Dial("tcp", *addr, &ssh.ClientConfig{
		User: "probe", Timeout: 10 * time.Second,
		HostKeyCallback: func(h string, r net.Addr, k ssh.PublicKey) error { pinned = k; return nil },
	})
	if pinned == nil {
		say("T1 probe: FAIL no host key")
		os.Exit(1)
	}
	say("T1 probe: ok key=%s %s", pinned.Type(), ssh.FingerprintSHA256(pinned))

	// T2: a wrong pin stops before any credential is sent.
	authTried := false
	other := pinned
	badCb := func(h string, r net.Addr, k ssh.PublicKey) error {
		if !bytes.Equal(k.Marshal(), []byte("not-the-key")) {
			return fmt.Errorf("host_key_changed")
		}
		return nil
	}
	_ = other
	cfg := &ssh.ClientConfig{
		User: *user, Timeout: 10 * time.Second, HostKeyCallback: badCb,
		Auth: []ssh.AuthMethod{ssh.PasswordCallback(func() (string, error) { authTried = true; return pw, nil })},
	}
	_, err = ssh.Dial("tcp", *addr, cfg)
	say("T2 wrong pin: err=%v passwordCallbackCalled=%v", err != nil, authTried)

	// T2b: the right pin, password auth.
	c, err := dial(*addr, *user, pw, ssh.FixedHostKey(pinned))
	if err != nil {
		say("T2b pinned login: FAIL %v", err)
		os.Exit(1)
	}
	say("T2b pinned login: ok")
	sudo := "sudo -S -p ''"
	pwl := []byte(pw + "\n")

	// T3: sudo password on stdin, no tty.
	o, e, err := run(c, sudo+" id -u", pwl)
	say("T3 sudo -S id -u: out=%q err=%v stderr=%q", strings.TrimSpace(o), err, strings.TrimSpace(e))

	// T3b: no password supplied: sudo must fail closed, not hang.
	t0 := time.Now()
	o, e, err = run(c, "sudo -n id -u", nil)
	say("T3b sudo -n without password: out=%q err=%v stderr=%q took=%s", strings.TrimSpace(o), err != nil, strings.TrimSpace(e), time.Since(t0).Round(time.Millisecond))

	// T3c: wrong password: sudo must fail with a clear status.
	o, e, err = run(c, sudo+" id -u", []byte("wrong-password\n"))
	say("T3c sudo wrong password: out=%q err=%v stderr=%q", strings.TrimSpace(o), err != nil, strings.TrimSpace(e))

	// T4: password line, then the script on the same stdin, run by bash -s.
	script := "id -u\necho script-rest-of-stdin-ok\n"
	o, e, err = run(c, sudo+" bash -s", append(append([]byte{}, pwl...), []byte(script)...))
	say("T4 sudo -S bash -s (password then script on stdin): out=%q err=%v stderr=%q", strings.ReplaceAll(strings.TrimSpace(o), "\n", "|"), err, strings.TrimSpace(e))

	// T5: token to a mode-0600 file in /run, from stdin (password line, then token line).
	id := "ab12cd34"
	tokfile := "/run/easyrmm-install-" + id + ".tok"
	cmd := sudo + " sh -c 'umask 077; cat > " + tokfile + "'"
	_, e, err = run(c, cmd, append(append([]byte{}, pwl...), []byte(token+"\n")...))
	say("T5 token file write: err=%v stderr=%q", err, strings.TrimSpace(e))
	o, _, _ = run(c, sudo+" sh -c 'stat -c \"%a %U %s\" "+tokfile+"; wc -c < "+tokfile+"'", pwl)
	say("T5 token file stat (mode owner size / bytes): %s", strings.ReplaceAll(strings.TrimSpace(o), "\n", " / "))
	o, _, _ = run(c, sudo+" sh -c 'read t; grep -c -F -e \"$t\" "+tokfile+"'", withLines(pw, token))
	say("T5 token file holds the token: %s", strings.TrimSpace(o))

	// T6: the install script (a stub for the documented install.sh, no egress here), written
	// from stdin, then run as a transient unit that outlives the SSH session.
	stub := `#!/bin/sh
set -u
tok=$(cat ` + tokfile + `)
rm -f ` + tokfile + `
export EASYRMM_TOKEN="$tok"
sleep 25
printf 'env_len=%s unit_done=%s\n' "${#EASYRMM_TOKEN}" "$(date +%s)" > /run/easyrmm-install-` + id + `.result
`
	scriptfile := "/run/easyrmm-install-" + id + ".sh"
	_, e, err = run(c, sudo+" sh -c 'umask 077; cat > "+scriptfile+"'", append(append([]byte{}, pwl...), []byte(stub)...))
	say("T6 script write: err=%v stderr=%q", err, strings.TrimSpace(e))
	o, e, err = run(c, sudo+" systemd-run --unit easyrmm-install-"+id+" --property=RuntimeMaxSec=1800 /bin/sh "+scriptfile, pwl)
	say("T6 systemd-run: out=%q err=%v stderr=%q", strings.TrimSpace(o), err, strings.TrimSpace(e))
	// the SSH connection goes away at once
	c.Close()
	say("T6 ssh session closed; waiting")
	time.Sleep(5 * time.Second)

	// New connection: the unit is still running, the token file is gone, the token is not in any cmdline.
	c2, err := dial(*addr, *user, pw, ssh.FixedHostKey(pinned))
	if err != nil {
		say("T6 re-login: FAIL %v", err)
		os.Exit(1)
	}
	o, _, _ = run(c2, "systemctl is-active easyrmm-install-"+id+".service", nil)
	say("T6 unit state after ssh closed (during run): %s", strings.TrimSpace(o))
	o, _, _ = run(c2, sudo+" sh -c 'test -e "+tokfile+" && echo token-file-present || echo token-file-gone'", pwl)
	say("T6 token file after unit start: %s", strings.TrimSpace(o))
	o, _, _ = run(c2, sudo+" bash -c 'read t; cat /proc/[0-9]*/cmdline 2>/dev/null | tr \"\\0\" \" \" | grep -c -F -f <(printf %s \"$t\") ; true'", withLines(pw, token))
	say("T6 token occurrences in any /proc cmdline: %s", strings.TrimSpace(o))
	time.Sleep(25 * time.Second)
	o, _, _ = run(c2, "systemctl is-active easyrmm-install-"+id+".service; systemctl show -p Result,ExecMainStatus,RuntimeMaxUSec easyrmm-install-"+id+".service | tr '\\n' ' '", nil)
	say("T6 unit after finish: %s", strings.ReplaceAll(strings.TrimSpace(o), "\n", " | "))
	o, _, _ = run(c2, sudo+" cat /run/easyrmm-install-"+id+".result", pwl)
	say("T6 result from the unit (token length seen in its env): %s", strings.TrimSpace(o))

	// T7: leak scan of everything a defender or a later user could read.
	leak := sudo + ` sh -c 'read t; n=0; for f in /var/log/auth.log /var/log/syslog /home/hvtest/.bash_history /root/.bash_history; do [ -f $f ] && c=$(grep -c -F -e "$t" $f) ; n=$((n+${c:-0})); c=0; done; echo token_in_files=$n; j=$(journalctl --no-pager 2>/dev/null | grep -c -F -e "$t"); echo token_in_journal=$j; ls /run/easyrmm-install-* 2>/dev/null | tr "\n" " "'`
	o, _, _ = run(c2, leak, withLines(pw, token))
	say("T7 leak scan: %s", strings.ReplaceAll(strings.TrimSpace(o), "\n", " "))
	pwleak := sudo + ` sh -c 'read p; j=$(journalctl --no-pager 2>/dev/null | grep -c -F -e "$p"); a=$(grep -c -F -e "$p" /var/log/auth.log 2>/dev/null); echo password_in_journal=$j password_in_authlog=${a:-0}'`
	o, _, _ = run(c2, pwleak, withLines(pw, pw))
	say("T7 password leak scan: %s", strings.TrimSpace(o))
	o, _, _ = run(c2, "journalctl --no-pager -t sudo 2>/dev/null | grep COMMAND | tail -3 | sed 's/.*COMMAND=/COMMAND=/' | cut -c1-110", nil)
	say("T7 what sudo logged (last 3 commands):\n%s", strings.TrimSpace(o))

	// T8: KVP daemon and the Hyper-V modules in the guest.
	o, _, _ = run(c2, "lsmod | awk '/^hv_/{printf \"%s \", $1}'; echo; ls /usr/sbin/hv_* /usr/lib/linux-tools*/hv_* 2>&1 | head -3; systemctl is-active hv-kvp-daemon hv-kvp-daemon.service 2>&1 | head -2; dpkg -l 2>/dev/null | awk '/hyperv|cloud-tools|hv-kvp/{print $2}' | head; uname -r; ls /var/lib/hyperv 2>&1 | head -3", nil)
	say("T8 kvp/hv in guest:\n%s", strings.TrimSpace(o))

	// T9: how the install scripts reach tools: curl/wget, systemd version, sudo version.
	o, _, _ = run(c2, "command -v curl wget systemd-run | tr '\\n' ' '; systemctl --version | head -1; sudo -V | head -1; cat /etc/os-release | grep PRETTY", nil)
	say("T9 tools: %s", strings.ReplaceAll(strings.TrimSpace(o), "\n", " | "))
	c2.Close()
}
