package hvrelay

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"regexp"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// A console that signs in with no account typed (ADR-0104, amendment): the host's agent makes a local user for the one session,
// gives it console rights to that one VM (Grant-VMConnectAccess) and removes both when the session ends. The password comes
// from the operating system's random source here, goes to the script on standard input, to the server in one control frame
// over the agent's own TLS stream, and is zeroed after. It is never logged, never in a job, a result or an error.
const (
	// AccountPrefix starts every temporary account's name; the dead-man removes accounts by it.
	AccountPrefix = "EasyRMM-C-"
	passwordLen   = 40
	// accountMargin is how long past the session's hard end an account may live before the dead-man removes it.
	accountMargin = 10 * time.Minute
	// SweepEvery is how often the dead-man looks for accounts past their expiry.
	SweepEvery = 5 * time.Minute
	scriptWait = 60 * time.Second
)

var accountName = regexp.MustCompile(`^` + AccountPrefix + `[0-9a-f]{8}$`)

// ValidAccountName says a name is one the agent makes: nothing else is ever created, revoked or removed by name.
func ValidAccountName(s string) bool { return accountName.MatchString(s) }

const (
	pwUpper  = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
	pwLower  = "abcdefghijklmnopqrstuvwxyz"
	pwDigit  = "0123456789"
	pwSymbol = "!#$%&*+-=?@^_" // none of these needs quoting in JSON or in a command line
	pwAll    = pwUpper + pwLower + pwDigit + pwSymbol
)

// NewAccountName makes a name from the random source: the prefix and 8 lower-case hex digits.
func NewAccountName() (string, error) {
	var b [4]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	return AccountPrefix + hex.EncodeToString(b[:]), nil
}

// NewPassword makes a password of 40 characters from the operating system's random source, with at least one upper-case
// letter, lower-case letter, digit and symbol (the host's complexity rule). Bytes are drawn without bias.
func NewPassword() (hvaccess.Secret, error) {
	const limit = 256 - 256%len(pwAll)
	for {
		out := make(hvaccess.Secret, 0, passwordLen)
		var buf [64]byte
		for len(out) < passwordLen {
			if _, err := rand.Read(buf[:]); err != nil {
				out.Zero()
				return nil, err
			}
			for _, c := range buf {
				if int(c) >= limit || len(out) == passwordLen {
					continue
				}
				out = append(out, pwAll[int(c)%len(pwAll)])
			}
		}
		if hasAll(out) {
			return out, nil
		}
		out.Zero()
	}
}

func hasAll(p []byte) bool {
	var up, lo, di, sy bool
	for _, c := range p {
		switch {
		case strings.IndexByte(pwUpper, c) >= 0:
			up = true
		case strings.IndexByte(pwLower, c) >= 0:
			lo = true
		case strings.IndexByte(pwDigit, c) >= 0:
			di = true
		default:
			sy = true
		}
	}
	return up && lo && di && sy
}

// CreateRequest is one account to make. The password is a Secret the caller zeroes.
type CreateRequest struct {
	User     string
	Password hvaccess.Secret
	VMID     string
	Expires  time.Time
}

// Accounts makes and removes the temporary accounts of a host. The Windows implementation runs one fixed script; tests use
// a fake.
type Accounts interface {
	// Create makes the account and its console grant, or refuses with one of the account_* codes before making anything.
	Create(ctx context.Context, r CreateRequest) *Refusal
	// Remove revokes the account's console access (to vmID, or to every VM when vmID is empty) and deletes it. Idempotent.
	Remove(ctx context.Context, user, vmID string) error
	// Sweep removes accounts: every one when all is true (an agent that has just started owns none), else those past their
	// expiry; accounts named in keep are left alone. It returns the names removed.
	Sweep(ctx context.Context, all bool, keep []string) ([]string, error)
}

// accountFrame is the one control frame that carries a password. It is built by hand from the secret's bytes (the Secret type
// marshals as "***", on purpose). The alphabet holds nothing JSON escapes.
func accountFrame(user string, pw hvaccess.Secret) []byte {
	u, _ := json.Marshal(user) // a name the package made
	b := make([]byte, 0, 64+len(u)+len(pw))
	b = append(b, `{"t":"`+hvaccess.ControlAccount+`","user":`...)
	b = append(b, u...)
	b = append(b, `,"password":"`...)
	b = append(b, pw...)
	return append(b, `"}`...)
}

// scriptInput is what the account script reads on standard input. The password is added last, by hand.
type scriptInput struct {
	Op      string   `json:"op"`
	User    string   `json:"user,omitempty"`
	VMID    string   `json:"vmId,omitempty"`
	Expires string   `json:"expires,omitempty"`
	All     bool     `json:"all,omitempty"`
	Keep    []string `json:"keep,omitempty"`
}

// scriptStdin builds the script's input: the JSON object, with the password (when there is one) added by hand as its last member.
func scriptStdin(in scriptInput, pw hvaccess.Secret) []byte {
	b, _ := json.Marshal(in) // names, a GUID and a time the package made
	if len(pw) == 0 {
		return b
	}
	out := make([]byte, 0, len(b)+len(pw)+16)
	out = append(out, b[:len(b)-1]...)
	out = append(out, `,"password":"`...)
	out = append(out, pw...)
	return append(out, `"}`...)
}

// scriptOutput is the script's one line of JSON. It never holds a password.
type scriptOutput struct {
	Ok      bool     `json:"ok"`
	Code    string   `json:"code"`
	Removed []string `json:"removed"`
}

// codeFor maps a code the script reports to a refusal the console shows. Anything the script did not name is account_refused.
func codeFor(s string) *Refusal {
	switch s {
	case "account_dc", "account_denied_network", "account_no_grant", "account_refused":
		return refuse(s)
	}
	return refuse("account_refused")
}

// expiryText is a time as the script reads it.
func expiryText(t time.Time) string { return t.UTC().Format("2006-01-02T15:04:05Z") }
