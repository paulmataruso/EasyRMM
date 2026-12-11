//go:build linux

package sshmgr

import (
	"bufio"
	"context"
	"errors"
	"net"
	"strconv"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"
)

// Checks that need the network: connecting to sshd after a change, and
// reading what the local firewall allows in.

// dialFn opens a connection; tests replace it.
var dialFn = func(ctx context.Context, addr string) (net.Conn, error) {
	d := net.Dialer{Timeout: 5 * time.Second}
	return d.DialContext(ctx, "tcp", addr)
}

// localAddrs lists the addresses of this computer; tests replace it.
var localAddrs = func() []net.IP {
	var out []net.IP
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return nil
	}
	for _, a := range addrs {
		if ipn, ok := a.(*net.IPNet); ok {
			out = append(out, ipn.IP)
		}
	}
	return out
}

// PortProbe is what connecting to one port showed.
type PortProbe struct {
	Port int `json:"port"`
	// Banner: the port answered with SSH-2.0-.
	Banner bool `json:"banner"`
	// Handshake: the key exchange completed (the host keys are readable and
	// sshd is serving).
	Handshake bool `json:"handshake"`
	// HostKeys are the SHA-256 fingerprints of the host key sshd offered.
	HostKeys []string `json:"hostKeys,omitempty"`
}

// probeHost is the address to connect to: loopback, unless sshd listens on
// named addresses only.
func probeHost(vals map[string][]string) string {
	for _, l := range vals["listenaddress"] {
		h, _ := splitListen(l)
		if h == "" || h == "0.0.0.0" || h == "::" || h == "*" {
			return "127.0.0.1"
		}
	}
	if l := vals["listenaddress"]; len(l) > 0 {
		h, _ := splitListen(l[0])
		return h
	}
	return "127.0.0.1"
}

// probePorts connects to each port, reads the banner and starts a key
// exchange. algs, when given, are the host key algorithms the exchange asks
// for (to see one particular host key).
func probePorts(ctx context.Context, e *Env, vals map[string][]string, ports []int, algs []string) []PortProbe {
	host := probeHost(vals)
	out := make([]PortProbe, 0, len(ports))
	for _, p := range ports {
		out = append(out, probeOne(ctx, net.JoinHostPort(host, strconv.Itoa(p)), p, algs))
	}
	return out
}

func probeOne(ctx context.Context, addr string, port int, algs []string) PortProbe {
	res := PortProbe{Port: port}
	conn, err := dialFn(ctx, addr)
	if err != nil {
		return res
	}
	_ = conn.SetDeadline(time.Now().Add(8 * time.Second))
	line, err := bufio.NewReader(conn).ReadString('\n')
	_ = conn.Close()
	if err != nil || !strings.HasPrefix(line, "SSH-2.0-") {
		return res
	}
	res.Banner = true
	conn, err = dialFn(ctx, addr)
	if err != nil {
		return res
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
	cfg := &ssh.ClientConfig{
		User: "easyrmm-probe",
		HostKeyCallback: func(_ string, _ net.Addr, key ssh.PublicKey) error {
			res.HostKeys = append(res.HostKeys, ssh.FingerprintSHA256(key))
			// The probe sends no credentials: it only reads the host key and ends the exchange here.
			return errProbeSeenKey
		},
		ClientVersion:     "SSH-2.0-EasyRMM-Probe",
		HostKeyAlgorithms: algs,
		Timeout:           10 * time.Second,
	}
	c, _, _, err := ssh.NewClientConn(conn, addr, cfg)
	if c != nil {
		_ = c.Close()
	}
	// The exchange is done once the host key was shown; the sign-in itself
	// is refused, which is the expected end.
	res.Handshake = len(res.HostKeys) > 0 && (err == nil || strings.Contains(err.Error(), "unable to authenticate") || strings.Contains(err.Error(), errProbeSeenKey.Error()))
	return res
}

// parseListen reads a ListenAddress value and returns its host part.
// errProbeSeenKey ends the probe's exchange once the host key was read.
var errProbeSeenKey = errors.New("host key read by the probe")

func parseListen(s string) (string, string) {
	h, p := splitListen(s)
	if p != "" {
		if n, err := strconv.Atoi(p); err != nil || n < 1 || n > 65535 {
			return "", "The port in " + s + " is not valid."
		}
	}
	if net.ParseIP(h) == nil {
		return "", s + " is not an IP address. Use an address of this computer."
	}
	return h, ""
}

// addressHere says whether an address is this computer's (or a wildcard).
func addressHere(h string) bool {
	ip := net.ParseIP(h)
	if ip == nil {
		return false
	}
	if ip.IsUnspecified() {
		return true
	}
	for _, a := range localAddrs() {
		if a.Equal(ip) {
			return true
		}
	}
	return false
}

// fwState is what the active firewall says about a TCP port.
type fwState struct {
	Active  bool
	Allowed bool
	Manager string
}

func portInSpec(spec string, port int) bool {
	spec = strings.Trim(spec, "{} ")
	for _, part := range strings.FieldsFunc(spec, func(r rune) bool { return r == ',' || r == ' ' }) {
		part = strings.TrimSpace(part)
		if part == "" {
			continue
		}
		lo, hi, isRange := strings.Cut(part, "-")
		if !isRange {
			lo, hi, isRange = strings.Cut(part, ":")
		}
		a, err := strconv.Atoi(lo)
		if err != nil {
			continue
		}
		if !isRange {
			if a == port {
				return true
			}
			continue
		}
		b, err := strconv.Atoi(hi)
		if err == nil && port >= a && port <= b {
			return true
		}
	}
	return false
}

// firewallAllows reads (and only reads) the firewall that is active: a
// manager first (firewalld, ufw), else nftables, else iptables.
func firewallAllows(ctx context.Context, e *Env, port int) fwState {
	if out, err := e.Run(ctx, "firewall-cmd", "--state"); err == nil && out.Code == 0 && strings.TrimSpace(out.Stdout) == "running" {
		return fwState{Active: true, Allowed: firewalldAllows(ctx, e, port), Manager: "firewalld"}
	}
	if out, err := e.Run(ctx, "ufw", "status", "verbose"); err == nil && out.Code == 0 && strings.HasPrefix(strings.TrimSpace(out.Stdout), "Status: active") {
		return fwState{Active: true, Allowed: ufwAllows(out.Stdout, port), Manager: "ufw"}
	}
	if out, err := e.Run(ctx, "nft", "list", "ruleset"); err == nil && out.Code == 0 && strings.TrimSpace(out.Stdout) != "" {
		if active, allowed := nftAllows(out.Stdout, port); active {
			return fwState{Active: true, Allowed: allowed, Manager: "nftables"}
		}
	}
	if out, err := e.Run(ctx, "iptables", "-S", "INPUT"); err == nil && out.Code == 0 && strings.TrimSpace(out.Stdout) != "" {
		if active, allowed := iptablesAllows(out.Stdout, port); active {
			return fwState{Active: true, Allowed: allowed, Manager: "iptables"}
		}
	}
	return fwState{}
}

func ufwAllows(out string, port int) bool {
	if strings.Contains(out, "Default: allow (incoming)") {
		return true
	}
	for _, l := range strings.Split(out, "\n") {
		f := strings.Fields(l)
		if len(f) < 3 {
			continue
		}
		allow := false
		for _, w := range f[1:] {
			if w == "ALLOW" {
				allow = true
			}
		}
		if !allow {
			continue
		}
		name := strings.TrimSuffix(strings.TrimSuffix(f[0], "/tcp"), "/udp")
		if strings.HasSuffix(f[0], "/udp") {
			continue
		}
		if portInSpec(name, port) || (f[0] == "OpenSSH" && port == 22) {
			return true
		}
	}
	return false
}

func firewalldAllows(ctx context.Context, e *Env, port int) bool {
	out, err := e.Run(ctx, "firewall-cmd", "--list-all")
	if err != nil || out.Code != 0 {
		return true // unreadable: do not block the change on a guess
	}
	for _, l := range strings.Split(out.Stdout, "\n") {
		k, v, ok := strings.Cut(strings.TrimSpace(l), ":")
		if !ok {
			continue
		}
		v = strings.TrimSpace(v)
		switch k {
		case "target":
			if v == "ACCEPT" {
				return true
			}
		case "ports":
			for _, f := range strings.Fields(v) {
				if p, ok := strings.CutSuffix(f, "/tcp"); ok && portInSpec(p, port) {
					return true
				}
			}
		case "services":
			for _, s := range strings.Fields(v) {
				info, err := e.Run(ctx, "firewall-cmd", "--info-service="+s)
				if err != nil {
					continue
				}
				for _, il := range strings.Split(info.Stdout, "\n") {
					if k2, v2, ok := strings.Cut(strings.TrimSpace(il), ":"); ok && k2 == "ports" {
						for _, f := range strings.Fields(v2) {
							if p, ok := strings.CutSuffix(f, "/tcp"); ok && portInSpec(p, port) {
								return true
							}
						}
					}
				}
			}
		case "rich rules":
		default:
			if strings.Contains(l, `port="`+strconv.Itoa(port)+`"`) && strings.Contains(l, "accept") {
				return true
			}
		}
	}
	return false
}

// nftDport is the port list of a rule's "dport" match.
func nftDport(l string) (string, bool) {
	_, d, ok := strings.Cut(l, "dport ")
	if !ok {
		return "", false
	}
	for _, stop := range []string{" accept", " counter", " log", " drop", " reject", " ct "} {
		if i := strings.Index(d, stop); i >= 0 {
			d = d[:i]
		}
	}
	return strings.TrimSpace(d), true
}

func containsAny(s string, subs ...string) bool {
	for _, x := range subs {
		if strings.Contains(s, x) {
			return true
		}
	}
	return false
}

// nftAllows reads `nft list ruleset`: every chain on the input hook that
// drops by default needs a rule that accepts the port.
func nftAllows(ruleset string, port int) (active, allowed bool) {
	allowed = true
	lines := strings.Split(ruleset, "\n")
	for i := 0; i < len(lines); i++ {
		t := strings.TrimSpace(lines[i])
		if !strings.HasPrefix(t, "chain ") || !strings.HasSuffix(t, "{") {
			continue
		}
		var body []string
		j := i + 1
		for ; j < len(lines) && strings.TrimSpace(lines[j]) != "}"; j++ {
			body = append(body, strings.TrimSpace(lines[j]))
		}
		i = j
		if len(body) == 0 || !strings.Contains(body[0], "hook input") {
			continue
		}
		active = true
		drops := strings.Contains(body[0], "policy drop")
		ok := false
		rules := body[1:]
		for k, r := range rules {
			rule := strings.TrimPrefix(r, "counter ")
			if k == len(rules)-1 && (strings.HasPrefix(rule, "drop") || strings.HasPrefix(rule, "reject")) {
				drops = true
			}
			if !strings.Contains(r, "accept") {
				continue
			}
			if d, has := nftDport(r); has {
				if strings.Contains(r, "tcp") && portInSpec(d, port) {
					ok = true
				}
			} else if !containsAny(r, "iif", "ct state", "udp", "icmp", "saddr") {
				ok = true // an unconditional accept
			}
		}
		if drops && !ok {
			allowed = false
		}
	}
	return active, allowed
}

// iptablesAllows reads `iptables -S INPUT`.
func iptablesAllows(out string, port int) (active, allowed bool) {
	drops, ok, jumps := false, false, false
	lines := strings.Split(strings.TrimSpace(out), "\n")
	for i, l := range lines {
		f := strings.Fields(l)
		if len(f) < 3 {
			continue
		}
		if f[0] == "-P" && f[2] != "ACCEPT" {
			drops = true
			active = true
		}
		if f[0] != "-A" {
			continue
		}
		active = true
		jump := ""
		for k, w := range f {
			if w == "-j" && k+1 < len(f) {
				jump = f[k+1]
			}
		}
		switch jump {
		case "ACCEPT":
			hasDport := false
			for k, w := range f {
				if (w == "--dport" || w == "--dports") && k+1 < len(f) {
					hasDport = true
					if portInSpec(strings.ReplaceAll(f[k+1], ",", " "), port) {
						ok = true
					}
				}
			}
			if !hasDport && !strings.Contains(l, "-i ") && !strings.Contains(l, "--state") && !strings.Contains(l, "--ctstate") &&
				!strings.Contains(l, "-p udp") && !strings.Contains(l, "icmp") && !strings.Contains(l, "-s ") {
				ok = true
			}
		case "DROP", "REJECT":
			if i == len(lines)-1 && !strings.Contains(l, "--dport") && !strings.Contains(l, "-p ") {
				drops = true
			}
		case "":
		default:
			jumps = true
		}
	}
	if jumps && !ok {
		ok = true // a chain this check does not follow: do not refuse on a guess
	}
	return active, !drops || ok
}
