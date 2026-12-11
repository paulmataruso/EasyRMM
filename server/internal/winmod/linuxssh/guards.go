package linuxssh

import (
	"bytes"
	"crypto/rsa"
	"encoding/json"
	"fmt"
	"net/netip"
	"slices"
	"strconv"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

func decodeStrict(data json.RawMessage, v any) error {
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(v); err != nil || dec.More() {
		return fmt.Errorf("the data does not match the action's result schema")
	}
	return nil
}

// stripSealed and stripApplied drop the sealed bytes from a result: they are read from the run's output by the result
// hook, stored as a credential, and never kept in the result.
func stripKeys(keys []SealedKey) {
	for i := range keys {
		keys[i].Enc, keys[i].CT = "", ""
	}
}

func stripSealed(v *Sealed)       { stripKeys(v.Sealed) }
func stripGenerated(v *Generated) { stripKeys(v.Sealed) }
func stripApplied(v *Applied)     { stripKeys(v.Sealed) }

// settingsSent are the settings a request carries.
func settingsSent(p map[string]any) []string {
	var out []string
	for name := range settingToSSHD {
		if _, ok := p[name]; ok {
			out = append(out, name)
		}
	}
	slices.Sort(out)
	return out
}

// checkSettings is the server's check of an sshd change: something to change, and each value in a form sshd takes.
// What depends on the computer (no_way_in, would_cut_session, port_not_allowed, address_not_here, overridden,
// sshd_invalid) is the agent's, from a real `sshd -t` and `sshd -T` on a private copy.
func checkSettings(p map[string]any) error {
	sent := settingsSent(p)
	if len(sent) == 0 {
		return apperr.Invalid("settings", "Choose at least one setting to change.")
	}
	if v, ok := p["ports"].(string); ok {
		seen := map[int]bool{}
		for _, f := range strings.Split(v, ",") {
			n, _ := strconv.Atoi(f)
			if n < 1 || n > 65535 || seen[n] {
				return apperr.Invalid("ports", "Give each port once, from 1 to 65535.")
			}
			seen[n] = true
		}
	}
	if v, ok := p["listenAddress"].(string); ok && v != "" {
		for _, f := range strings.Split(v, ",") {
			host := f
			if h, port, ok := strings.Cut(f, ":"); ok && !strings.Contains(port, ":") && !strings.HasPrefix(f, "[") {
				if n, err := strconv.Atoi(port); err != nil || n < 1 || n > 65535 {
					return apperr.Invalid("listenAddress", "A port after the address is from 1 to 65535.")
				}
				host = h
			}
			host = strings.Trim(host, "[]")
			if _, err := netip.ParseAddr(host); err != nil && !validHostname(host) {
				return apperr.Invalid("listenAddress", "Give addresses or names, separated by commas.")
			}
		}
	}
	if v, ok := p["maxStartups"].(string); ok && strings.Contains(v, ":") {
		parts := strings.Split(v, ":")
		a, _ := strconv.Atoi(parts[0])
		rate, _ := strconv.Atoi(parts[1])
		c, _ := strconv.Atoi(parts[2])
		if rate < 1 || rate > 100 || a > c {
			return apperr.Invalid("maxStartups", "Use start:rate:full with a rate of 1 to 100 and start not above full.")
		}
	}
	return nil
}

func validHostname(s string) bool {
	if s == "" || len(s) > 253 {
		return false
	}
	for _, r := range s {
		if (r < 'a' || r > 'z') && (r < 'A' || r > 'Z') && (r < '0' || r > '9') && r != '.' && r != '-' {
			return false
		}
	}
	return true
}

// checkKeyBits checks the key size against the type: ed25519 has none, ecdsa 256, 384 or 521, rsa 3072 or 4096 (0 is
// the type's default).
func checkKeyBits(p map[string]any) error {
	t, _ := p["type"].(string)
	if t == "" {
		t = "ed25519"
	}
	bits, _ := p["bits"].(int64)
	ok := bits == 0
	switch t {
	case "ecdsa":
		ok = ok || bits == 256 || bits == 384 || bits == 521
	case "rsa":
		ok = ok || bits == 3072 || bits == 4096
	}
	if !ok {
		return apperr.Invalid("bits", "This size does not suit the key type: ecdsa 256, 384 or 521; rsa 3072 or 4096; ed25519 has none.")
	}
	return nil
}

// CheckAuthorizedLine is the server's check of an authorized_keys line: one line, one key of a type that is still
// sound, and only the options ADR-0102 allows (from=, expiry-time=, restrict and the no-* options). command=,
// environment=, permitopen=, permitlisten= and tunnel= are refused. The agent checks again on the computer.
func CheckAuthorizedLine(line string) string {
	if strings.ContainsAny(line, "\r\n") {
		return "Give one key on one line."
	}
	key, _, options, rest, err := ssh.ParseAuthorizedKey([]byte(line))
	if err != nil || len(bytes.TrimSpace(rest)) > 0 {
		return "This is not one public key line."
	}
	if key.Type() == "ssh-dss" {
		return "DSA keys are not accepted."
	}
	if ck, ok := key.(ssh.CryptoPublicKey); ok {
		if rk, ok := ck.CryptoPublicKey().(*rsa.PublicKey); ok && rk.N.BitLen() < 2048 {
			return "This RSA key is shorter than 2048 bits."
		}
	}
	for _, o := range options {
		name, _, _ := strings.Cut(o, "=")
		if name != "from" && name != "expiry-time" && name != "restrict" && !strings.HasPrefix(name, "no-") {
			return "The option " + name + " is not allowed. Only from=, expiry-time=, restrict and no-* are."
		}
	}
	return ""
}

// guardHardening refuses a change to a setting the hardening module's drop-in sets (409 managed_by_hardening), from
// the last status the server read. A missing or old status is not a refusal: the agent checks on the computer.
func guardHardening(look winmod.SnapshotLookup, p map[string]any) error {
	raw, ok := look(Name(ActStatus), 5*time.Minute)
	if !ok {
		return nil
	}
	var st Status
	if json.Unmarshal(raw, &st) != nil {
		return nil //nolint:nilerr // an unreadable old status is not a refusal: the agent checks on the computer
	}
	for _, name := range settingsSent(p) {
		key := settingToSSHD[name]
		for _, h := range st.HardeningKeys {
			if strings.EqualFold(h, key) {
				return apperr.Conflict("managed_by_hardening", key+" is set by the hardening module. Change it there.")
			}
		}
	}
	return nil
}
