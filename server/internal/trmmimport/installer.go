package trmmimport

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"net/url"
	"regexp"
	"strings"
	"unicode/utf8"

	"github.com/google/uuid"
)

// The installer body EasyRMM sends through TRMM (ADR-0123, section 5): a few
// lines that fetch this server's own install.ps1 or install.sh, the same as an
// ordinary install, and run it with the run's deployment token for the
// computer's site. TRMM runs it as SYSTEM or root. The body holds no "{{",
// which TRMM would read as one of its snippets or variables.

// Address is one of this server's addresses a computer may install from: its
// URL and, for an address certified by the server's own authority, the pins
// its installers check (the Windows key pin in hex, the curl pin).
type Address struct {
	URL     string `json:"url"`
	KeyPin  string `json:"-"`
	CurlPin string `json:"-"`
}

var (
	tokenPattern   = regexp.MustCompile(`^ert_[A-Za-z0-9_-]{20,100}$`)
	keyPinPattern  = regexp.MustCompile(`^[0-9A-F]{64}$`)
	curlPinPattern = regexp.MustCompile(`^sha256//[A-Za-z0-9+/=]{20,100}$`)
)

var errBadInstaller = errors.New("trmmimport: the installer cannot be written for this address or token")

// serverURL checks an address before it is written into a body: http or
// https, a host, nothing that could end a quoted string.
func serverURL(a Address) (string, bool, error) {
	s := strings.TrimSuffix(a.URL, "/")
	u, err := url.Parse(s)
	if err != nil || u.Host == "" || (u.Scheme != "https" && u.Scheme != "http") || u.User != nil || u.RawQuery != "" || u.Fragment != "" ||
		strings.ContainsAny(s, "'\"`$\\ \t\r\n;{}") {
		return "", false, errBadInstaller
	}
	return s, u.Scheme == "https", nil
}

// InstallerBody is the body sent for a computer of platform, installing from
// address with the token. shell is TRMM's name for its interpreter.
func InstallerBody(platform string, a Address, token string) (shell, code string, err error) {
	server, https, err := serverURL(a)
	if err != nil || !tokenPattern.MatchString(token) {
		return "", "", errBadInstaller
	}
	switch platform {
	case PlatformWindows:
		if a.KeyPin != "" && !keyPinPattern.MatchString(a.KeyPin) {
			return "", "", errBadInstaller
		}
		return "powershell", windowsBody(server, a.KeyPin, token), nil
	case PlatformLinux:
		if a.CurlPin != "" && !curlPinPattern.MatchString(a.CurlPin) {
			return "", "", errBadInstaller
		}
		return "shell", linuxBody(server, a.CurlPin, token, https), nil
	}
	return "", "", errBadInstaller
}

func windowsBody(server, keyPin, token string) string {
	var b strings.Builder
	b.WriteString(`# EasyRMM agent install, sent by EasyRMM through TacticalRMM (ADR-0123).
# It downloads this EasyRMM server's own installer and runs it with a
# deployment token for one site, which expires within a day. TacticalRMM's
# agent is left as it is.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072
$env:EASYRMM_TOKEN = '` + token + `'
try {
`)
	if keyPin != "" {
		b.WriteString(`    [Net.ServicePointManager]::ServerCertificateValidationCallback = { param($s, $c) ([BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($c.GetPublicKey())) -replace '-') -eq '` + keyPin + `' }
    try { $i = (New-Object Net.WebClient).DownloadString('` + server + `/api/agent/v1/install.ps1') } finally { [Net.ServicePointManager]::ServerCertificateValidationCallback = $null }
`)
	} else {
		b.WriteString(`    $i = (New-Object Net.WebClient).DownloadString('` + server + `/api/agent/v1/install.ps1')
`)
	}
	b.WriteString(`    & ([scriptblock]::Create($i))
} catch {
    Write-Output "easyrmm: $($_.Exception.Message)"
    exit 1
} finally {
    Remove-Item Env:EASYRMM_TOKEN -ErrorAction SilentlyContinue
}
`)
	return b.String()
}

func linuxBody(server, curlPin, token string, https bool) string {
	proto := ""
	if https {
		proto = "--proto '=https' "
	}
	var b strings.Builder
	b.WriteString(`#!/bin/sh
# EasyRMM agent install, sent by EasyRMM through TacticalRMM (ADR-0123).
# It downloads this EasyRMM server's own installer and runs it with a
# deployment token for one site, which expires within a day. TacticalRMM's
# agent is left as it is.
set -eu
EASYRMM_TOKEN='` + token + `'
export EASYRMM_TOKEN
SERVER='` + server + `'
TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT INT TERM
`)
	if curlPin != "" {
		b.WriteString(`command -v curl >/dev/null 2>&1 || { echo "easyrmm: curl is required" >&2; exit 1; }
curl -fsSL ` + proto + `--insecure --pinnedpubkey '` + curlPin + `' -o "$TMP" "$SERVER/api/agent/v1/install.sh"
`)
	} else {
		wgetHTTPS := ""
		if https {
			wgetHTTPS = "--https-only "
		}
		b.WriteString(`if command -v curl >/dev/null 2>&1; then
	curl -fsSL ` + proto + `-o "$TMP" "$SERVER/api/agent/v1/install.sh"
elif command -v wget >/dev/null 2>&1; then
	wget -q ` + wgetHTTPS + `-O "$TMP" "$SERVER/api/agent/v1/install.sh"
else
	echo "easyrmm: curl or wget is required" >&2
	exit 1
fi
`)
	}
	b.WriteString(`sh "$TMP"
`)
	return b.String()
}

// BodySHA256 is the SHA-256 of a body as sent, in lower-case hex.
func BodySHA256(code string) string {
	sum := sha256.Sum256([]byte(code))
	return hex.EncodeToString(sum[:])
}

// enrolledLine is what EasyRMM's agent prints when it is enrolled
// (agent/cmd/easyrmm-agent/main.go): "Enrolled with <server> as device <id>."
// after enrolling now, "Already enrolled with <server> as device <id>." when
// it was enrolled before.
var enrolledLine = regexp.MustCompile(`(?m)\b(Already enrolled|Enrolled) with (\S+) as device ([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\.`)

// Enrolled is what the installer's answer says of the device.
type Enrolled struct {
	Device  uuid.UUID
	Already bool
	Server  string
}

// ParseEnrolled finds the last enrollment line in the installer's output.
func ParseEnrolled(out string) (Enrolled, bool) {
	all := enrolledLine.FindAllStringSubmatch(out, -1)
	if len(all) == 0 {
		return Enrolled{}, false
	}
	m := all[len(all)-1]
	id, err := uuid.Parse(m[3])
	if err != nil {
		return Enrolled{}, false
	}
	return Enrolled{Device: id, Already: m[1] == "Already enrolled", Server: m[2]}, true
}

// MaxOutput is how much of TRMM's answer a move keeps.
const MaxOutput = 4096

// cutOutput keeps the end of s within max bytes, on a character boundary,
// marking that the beginning was cut: an installer's error is at its end.
func cutOutput(s string, max int) string {
	s = strings.ToValidUTF8(s, "\uFFFD")
	if len(s) <= max {
		return s
	}
	const mark = "[…]\n"
	keep := max - len(mark)
	start := len(s) - keep
	for start < len(s) && !utf8.RuneStart(s[start]) {
		start++
	}
	return mark + s[start:]
}

// redact replaces each secret in s, so that nothing stored or shown holds the
// API key or a deployment token, whatever TRMM or the computer echoed.
func redact(s string, secrets ...string) string {
	for _, sec := range secrets {
		if len(sec) >= 8 {
			s = strings.ReplaceAll(s, sec, "[redacted]")
		}
	}
	return s
}

// answerText is TRMM's answer as a move keeps it.
func answerText(a *ScriptAnswer) string {
	if a.Word != "" {
		return a.Word
	}
	out := a.Stdout
	if strings.TrimSpace(a.Stderr) != "" {
		if out != "" && !strings.HasSuffix(out, "\n") {
			out += "\n"
		}
		out += "--- stderr ---\n" + a.Stderr
	}
	return out
}
