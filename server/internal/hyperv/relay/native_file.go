package relay

import (
	"crypto"
	"crypto/x509"
	"encoding/binary"
	"errors"
	"fmt"
	"net/netip"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf16"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/rdpsign"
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

// FileBuilder makes the file's name and text: NewFileBuilder, which signs when it is given a signer.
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

// FileSigner returns the certificate chain (the gateway name's own certificate first) and the key a file is signed with, at the
// moment of the download. An error, or a key rdpsign does not accept, gives an unsigned file: signing only changes what mstsc
// shows, so it must never stop a download.
type FileSigner func(gateway string) (chain []*x509.Certificate, key crypto.Signer, err error)

// DefaultFileBuilder writes the unsigned file.
func DefaultFileBuilder(in FileInput) (string, []byte, error) { return buildFile(in, nil) }

// NewFileBuilder is the one builder for the three kinds of file (a computer's own Remote Desktop, a virtual machine's guest
// Remote Desktop, a virtual machine's console), signed with the key and certificate the signer returns. Every value is checked:
// no line break, no NUL, nothing a line could be split by; and never a password (ADR-0107, "The file").
func NewFileBuilder(sign FileSigner) FileBuilder {
	return func(in FileInput) (string, []byte, error) { return buildFile(in, sign) }
}

// signedScope is the set of settings the signature covers, in the order of Microsoft's list (the order the signed text is built
// in). It is the set mstsc accepted in the spike's run M-5: the target, the pre-connection string, the port, the security layer
// and the gateway's names. mstsc refuses a signed file whose PCB is outside the scope ("This RDP File is corrupted"), and
// honors the token and the account outside it.
var signedScope = []struct{ name, key string }{
	{"Full Address", "full address:s:"},
	{"Alternate Full Address", "alternate full address:s:"},
	{"PCB", "pcb:s:"},
	{"Server Port", "server port:i:"},
	{"Negotiate Security Layer", "negotiate security layer:i:"},
	{"GatewayHostname", "gatewayhostname:s:"},
	{"GatewayUsageMethod", "gatewayusagemethod:i:"},
	{"GatewayProfileUsageMethod", "gatewayprofileusagemethod:i:"},
	{"GatewayCredentialsSource", "gatewaycredentialssource:i:"},
}

func buildFile(in FileInput, sign FileSigner) (string, []byte, error) {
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
	// A temporary account is deleted when its session ends, so the app could not sign in again after a lost connection.
	reconnect := hvaccess.FileAutoReconnect
	if in.Username != "" {
		reconnect = 0
	}
	lines := []string{
		"full address:s:" + in.Label,
		// The same name again: Microsoft's list of signed settings has both, and the signed files the spike tried carried both.
		"alternate full address:s:" + in.Label,
		"server port:i:" + strconv.Itoa(port),
		"gatewayhostname:s:" + in.Gateway,
		"gatewayusagemethod:i:" + strconv.Itoa(hvaccess.FileGatewayUsageMethod),
		"gatewayprofileusagemethod:i:" + strconv.Itoa(hvaccess.FileGatewayProfileUsageMethod),
		"gatewaycredentialssource:i:" + strconv.Itoa(hvaccess.FileGatewayCredentialsSource),
		"gatewayaccesstoken:s:" + in.Token,
		"promptcredentialonce:i:0",
		"authentication level:i:" + strconv.Itoa(hvaccess.FileAuthenticationLevel),
		"prompt for credentials:i:1",
		"autoreconnection enabled:i:" + strconv.Itoa(reconnect),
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
	lines = append(lines, signature(lines, in.Gateway, sign)...)
	now := in.Now
	if now.IsZero() {
		now = time.Now()
	}
	name := fmt.Sprintf("%s-%s.rdp", in.Label, now.UTC().Format("20060102-1504"))
	return name, FileBytes(strings.Join(lines, "\r\n") + "\r\n"), nil
}

// FileBytes is a file's text as it is saved: UTF-16LE with a byte order mark, the encoding of the signed files mstsc accepted in
// the spike (run M-5; a signed file in another encoding is unproven).
func FileBytes(text string) []byte {
	return append([]byte{0xff, 0xfe}, rdpsign.UTF16LE(text)...)
}

// FileText reads a file made by FileBytes back as text.
func FileText(b []byte) string {
	if len(b) >= 2 && b[0] == 0xff && b[1] == 0xfe {
		b = b[2:]
	}
	u := make([]uint16, len(b)/2)
	for i := range u {
		u[i] = binary.LittleEndian.Uint16(b[2*i:])
	}
	return string(utf16.Decode(u))
}

// signature is the "signscope" and "signature" lines of the file, or nothing when there is no signer or its key cannot sign.
func signature(lines []string, gateway string, sign FileSigner) []string {
	if sign == nil {
		return nil
	}
	chain, key, err := sign(gateway)
	if err != nil || len(chain) == 0 || !rdpsign.Signable(chain[0], key) {
		return nil
	}
	var set []rdpsign.Setting
	for _, sc := range signedScope {
		for _, l := range lines {
			if strings.HasPrefix(l, sc.key) {
				set = append(set, rdpsign.Setting{Name: sc.name, Line: l})
				break
			}
		}
	}
	scope, sig, err := rdpsign.Sign(set, chain, key)
	if err != nil {
		return nil
	}
	return []string{"signscope:s:" + scope, "signature:s:" + sig}
}

// hostLiteral allows an IP address or a host name made of letters, digits, dots and dashes, with a port after one colon when the
// console is served on another port than 443.
func hostLiteral(s string) bool {
	if s == "" || len(s) > 260 {
		return false
	}
	if host, port, ok := strings.Cut(s, ":"); ok && !strings.Contains(port, ":") {
		n, err := strconv.Atoi(port)
		if err != nil || n < 1 || n > 65535 || port != strconv.Itoa(n) || len(host) > 253 {
			return false
		}
		s = host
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
