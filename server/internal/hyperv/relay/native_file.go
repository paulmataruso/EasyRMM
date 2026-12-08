package relay

import (
	"errors"
	"fmt"
	"net/netip"
	"strconv"
	"strings"
	"time"
	"unicode"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// FileInput is what the .rdp file of a native session is made from (ADR-0107, "The file"). It holds the one-time token, which
// is the only secret the file ever carries; a password never goes in.
type FileInput struct {
	Kind    string
	Label   string
	Gateway string
	Token   string
	// Clipboard is whether the organization lets this kind of session use the clipboard.
	Clipboard bool
	// VMID is the console's pre-connection string; empty for the other kinds.
	VMID string
	// Username is the temporary account's name, for a console that has one; empty otherwise.
	Username string
	Now      time.Time
}

// FileBuilder makes the file's name and text. The edge package replaces the default with one that also signs the file.
type FileBuilder func(FileInput) (name string, text []byte, err error)

// Label is the name Windows shows for the connection: the computer's or VM's own name and the first 8 hex digits of its ID, in
// letters, digits and dashes, at most 63. It is never a real host name the target's certificate could match (ADR-0107 decision
// 10), and two computers with the same name in different organizations get different labels.
func Label(name string, id string) string {
	hex := strings.Map(func(r rune) rune {
		if r >= '0' && r <= '9' || r >= 'a' && r <= 'f' {
			return r
		}
		if r >= 'A' && r <= 'F' {
			return unicode.ToLower(r)
		}
		return -1
	}, id)
	if len(hex) > 8 {
		hex = hex[:8]
	}
	var b strings.Builder
	dash := false
	for _, r := range name {
		switch {
		case r < 0x80 && (unicode.IsLetter(r) || unicode.IsDigit(r)):
			b.WriteRune(unicode.ToLower(r))
			dash = false
		case !dash && b.Len() > 0:
			b.WriteByte('-')
			dash = true
		}
	}
	base := strings.Trim(b.String(), "-")
	if base == "" {
		base = "computer"
	}
	if room := hvaccess.NativeLimitLabelMax - len(hex) - 1; len(base) > room {
		base = strings.Trim(base[:room], "-")
	}
	return base + "-" + hex
}

// DefaultFileBuilder writes the unsigned file. Every value is checked: no line break, no NUL, nothing a line could be split by.
func DefaultFileBuilder(in FileInput) (string, []byte, error) {
	for _, v := range []string{in.Label, in.Gateway, in.Token, in.VMID, in.Username} {
		if strings.ContainsAny(v, "\r\n\x00") {
			return "", nil, errors.New("a value of the file holds a line break")
		}
	}
	if !validToken(in.Token) {
		return "", nil, errors.New("not a gateway token")
	}
	if in.Label == "" || !hostLiteral(in.Gateway) {
		return "", nil, errors.New("not a name")
	}
	port := hvaccess.DeviceRDPPort
	if in.Kind == hvaccess.KindConsole {
		port = hvaccess.ConsolePort
	}
	clip := 0
	if in.Clipboard && in.Kind != hvaccess.KindConsole {
		clip = 1
	}
	lines := []string{
		"full address:s:" + in.Label,
		"server port:i:" + strconv.Itoa(port),
		"gatewayhostname:s:" + in.Gateway,
		"gatewayusagemethod:i:" + strconv.Itoa(hvaccess.FileGatewayUsageMethod),
		"gatewayprofileusagemethod:i:" + strconv.Itoa(hvaccess.FileGatewayProfileUsageMethod),
		"gatewaycredentialssource:i:" + strconv.Itoa(hvaccess.FileGatewayCredentialsSource),
		"gatewayaccesstoken:s:" + in.Token,
		"promptcredentialonce:i:0",
		"authentication level:i:" + strconv.Itoa(hvaccess.FileAuthenticationLevel),
		"prompt for credentials:i:1",
		"autoreconnection enabled:i:" + strconv.Itoa(hvaccess.FileAutoReconnect),
		"redirectclipboard:i:" + strconv.Itoa(clip),
		"redirectprinters:i:0",
		"redirectcomports:i:0",
		"redirectsmartcards:i:0",
		"drivestoredirect:s:",
	}
	if in.Username != "" {
		lines = append(lines, "username:s:"+in.Username)
	}
	if in.Kind == hvaccess.KindConsole {
		id, ok := normGUID(in.VMID)
		if !ok {
			return "", nil, errors.New("not a VM ID")
		}
		// The console is VMMS, not a Remote Desktop server: no security layer before the pre-connection blob.
		lines = append(lines, "pcb:s:"+id, "negotiate security layer:i:0")
	}
	now := in.Now
	if now.IsZero() {
		now = time.Now()
	}
	name := fmt.Sprintf("%s-%s.rdp", in.Label, now.UTC().Format("20060102-1504"))
	return name, []byte(strings.Join(lines, "\r\n") + "\r\n"), nil
}

// hostLiteral allows an IP address or a host name made of letters, digits, dots and dashes.
func hostLiteral(s string) bool {
	if s == "" || len(s) > 253 {
		return false
	}
	if _, err := netip.ParseAddr(s); err == nil {
		return !strings.Contains(s, "%")
	}
	for _, r := range s {
		if (r < 'a' || r > 'z') && (r < 'A' || r > 'Z') && (r < '0' || r > '9') && r != '.' && r != '-' {
			return false
		}
	}
	return true
}
