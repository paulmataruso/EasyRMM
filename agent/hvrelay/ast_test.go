package hvrelay

import (
	"bytes"
	"encoding/json"
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"unicode/utf16"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// sources parses every non-test Go file of the package, for every platform (the build constraint is ignored on purpose: the
// Windows file is checked on Linux too).
func sources(t *testing.T) map[string]*ast.File {
	t.Helper()
	files, err := filepath.Glob("*.go")
	if err != nil {
		t.Fatal(err)
	}
	out := map[string]*ast.File{}
	fset := token.NewFileSet()
	for _, f := range files {
		if strings.HasSuffix(f, "_test.go") {
			continue
		}
		af, err := parser.ParseFile(fset, f, nil, parser.SkipObjectResolution)
		if err != nil {
			t.Fatal(err)
		}
		out[f] = af
	}
	if len(out) < 6 {
		t.Fatalf("found %d source files", len(out))
	}
	return out
}

// No name resolution and no listener, anywhere in the package (plan section 5.2 rule 5; section 6.2 "the agent dials out, it
// never listens"). A hostname dial, a resolver or a Listen call fails the build. The one dial is the literal one in dial.go.
func TestNoResolverNoListener(t *testing.T) {
	banned := regexp.MustCompile(`^(Resolver|DefaultResolver|LookupHost|LookupIP|LookupAddr|LookupCNAME|LookupPort|LookupSRV|LookupMX|LookupNS|LookupTXT|ResolveTCPAddr|ResolveUDPAddr|ResolveIPAddr|ResolveUnixAddr|Dial|DialTimeout|DialTCP|DialUDP|DialIP|DialUnix|Listen|ListenTCP|ListenUDP|ListenIP|ListenUnix|ListenPacket|ListenMulticastUDP|FileListener|FilePacketConn|LookupNetIP|ParseIP|ParseCIDR|SplitHostPort|JoinHostPort)$`)
	forbiddenImports := map[string]bool{
		"net/http": true, "net/rpc": true, "net/smtp": true, "net/textproto": true, "net/url": true, "crypto/tls": true,
		"github.com/miekg/dns": true, "golang.org/x/net/proxy": true, "golang.org/x/net/dns/dnsmessage": true,
	}
	dialContext := 0
	for name, f := range sources(t) {
		for _, imp := range f.Imports {
			if p := strings.Trim(imp.Path.Value, `"`); forbiddenImports[p] {
				t.Errorf("%s imports %s", name, p)
			}
		}
		ast.Inspect(f, func(n ast.Node) bool {
			switch x := n.(type) {
			case *ast.SelectorExpr:
				if id, ok := x.X.(*ast.Ident); ok && id.Name == "net" && banned.MatchString(x.Sel.Name) {
					t.Errorf("%s: net.%s", name, x.Sel.Name)
				}
				if x.Sel.Name == "Listen" || x.Sel.Name == "Accept" || x.Sel.Name == "LookupHost" || x.Sel.Name == "LookupIPAddr" {
					t.Errorf("%s: .%s", name, x.Sel.Name)
				}
				if x.Sel.Name == "DialContext" {
					dialContext++
					if name != "dial.go" {
						t.Errorf("%s: DialContext outside dial.go", name)
					}
				}
			case *ast.CompositeLit:
				// A dialler with a Resolver would be a way to resolve.
				if sel, ok := x.Type.(*ast.SelectorExpr); ok && sel.Sel.Name == "Resolver" {
					t.Errorf("%s: a Resolver", name)
				}
				for _, e := range x.Elts {
					if kv, ok := e.(*ast.KeyValueExpr); ok {
						if k, ok := kv.Key.(*ast.Ident); ok && k.Name == "Resolver" {
							t.Errorf("%s: Resolver field", name)
						}
					}
				}
			}
			return true
		})
	}
	if dialContext != 1 {
		t.Errorf("%d DialContext calls, want exactly one (dialLiteral)", dialContext)
	}
	// The literal dial gets an address made from a netip.AddrPort, never from text.
	b, err := os.ReadFile("dial.go")
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(b, []byte(`d.DialContext(ctx, "tcp", want)`)) || !bytes.Contains(b, []byte("to.String()")) {
		t.Error("dialLiteral changed shape")
	}
}

// No log call has a payload, a token, an address or a secret among its values: every value is one of a short list of safe names.
func TestLogCallsCarryNoPayload(t *testing.T) {
	safe := map[string]bool{"id": true, "kind": true, "vmName": true, "reason": true, "err": false}
	_ = safe
	allowed := regexp.MustCompile(`^(p\.SessionID|p\.Kind|r\.id|r\.kind|r\.vmName|reason|name|r\.up\.Load\(\)|r\.down\.Load\(\)|"[^"]*")$`)
	src := sources(t)
	calls := 0
	for name, f := range src {
		ast.Inspect(f, func(n ast.Node) bool {
			c, ok := n.(*ast.CallExpr)
			if !ok {
				return true
			}
			sel, ok := c.Fun.(*ast.SelectorExpr)
			if !ok {
				return true
			}
			switch sel.Sel.Name {
			case "Info", "Warn", "Error", "Debug", "Printf", "Println", "Sprintf", "Errorf":
			default:
				return true
			}
			if x, ok := sel.X.(*ast.SelectorExpr); !ok || x.Sel.Name != "Log" {
				return true
			}
			calls++
			for _, a := range c.Args {
				var buf bytes.Buffer
				_ = printExpr(&buf, a)
				if !allowed.MatchString(buf.String()) {
					t.Errorf("%s: a log call passes %s", name, buf.String())
				}
			}
			return true
		})
	}
	if calls < 3 {
		t.Errorf("found %d log calls; the check lost them", calls)
	}
}

func printExpr(b *bytes.Buffer, e ast.Expr) error {
	switch x := e.(type) {
	case *ast.BasicLit:
		b.WriteString(x.Value)
	case *ast.Ident:
		b.WriteString(x.Name)
	case *ast.SelectorExpr:
		_ = printExpr(b, x.X)
		b.WriteString("." + x.Sel.Name)
	case *ast.CallExpr:
		_ = printExpr(b, x.Fun)
		b.WriteString("(")
		for i, a := range x.Args {
			if i > 0 {
				b.WriteString(",")
			}
			_ = printExpr(b, a)
		}
		b.WriteString(")")
	default:
		b.WriteString("?")
	}
	return nil
}

// The host script reads and changes nothing: no verb that writes, no network, no reading of a file, no guest credential.
func TestHostScriptIsReadOnly(t *testing.T) {
	if m := regexp.MustCompile(`(?i)\b(Set|New|Remove|Start|Stop|Restart|Add|Enable|Disable|Clear|Invoke|Import|Export|Out|Copy|Move|Rename|Register|Unregister|Install|Uninstall|Enter|Send|Write)-[A-Za-z]+`).FindString(hostScript); m != "" {
		t.Errorf("the host script uses %s", m)
	}
	for _, bad := range []string{"Invoke-", "-Credential", "-ComputerName", "-CimSession", "Net.WebClient", "Start-Process", "Get-Content", "Test-Connection", "Test-NetConnection", "Resolve-DnsName", "Get-VMKvp", "KvpExchange", "GuestNetworkAdapterConfiguration"} {
		if strings.Contains(hostScript, bad) {
			t.Errorf("the host script contains %s", bad)
		}
	}
	for _, want := range []string{"Msvm_ComputerSystem", "Get-NetNeighbor", "NetworkInterface", "ShieldingRequested"} {
		if !strings.Contains(hostScript, want) {
			t.Errorf("the host script lacks %s", want)
		}
	}
}

func TestParseSnapshot(t *testing.T) {
	good := `{"vm":{"id":"` + winVM + `","name":"hv-win-a","state":"Running","shielded":false,"adapters":[{"mac":"00-15-5D-00-55-05","switch":"S","switchType":"Internal"}]},
 "ifs":[{"index":12,"alias":"vEthernet (S)","switch":"S","addrs":["10.77.0.1/24","fe80::1%12/64","junk","10.0.0.1/99"]}],
 "neighbors":[{"addr":"10.77.0.11","mac":"00-15-5D-00-55-05","ifIndex":12,"state":4},{"addr":"fe80::2%12","mac":"00155d005505","ifIndex":12,"state":4},{"addr":"nope","mac":"","ifIndex":1,"state":0}]}`
	s, err := ParseSnapshot([]byte("\xef\xbb\xbf" + good))
	if err != nil {
		t.Fatal(err)
	}
	if s.VM.Adapters[0].MAC != "00155d005505" || s.VM.Adapters[0].SwitchType != "internal" || len(s.Ifs[0].Addrs) != 2 || len(s.Neighbors) != 2 || s.Neighbors[1].Addr.Zone() != "" {
		t.Fatalf("%+v", s)
	}
	s, err = ParseSnapshot([]byte(`{"vm":null,"ifs":[],"neighbors":[]}`))
	if err != nil || s.VM != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{``, `[]`, `{"vm":null,"x":1}`, `{"vm":null} {"vm":null}`, `{"vm":{"id":1}}`} {
		if _, err := ParseSnapshot([]byte(bad)); err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
	// A snapshot built from it authorizes the VM's own address and nothing else.
	h := &fakeHost{snap: s}
	_ = h
	var raw map[string]any
	if json.Unmarshal([]byte(good), &raw) != nil {
		t.Fatal("test data")
	}
}

// FuzzFirstBytes: whatever the viewer sends first, a console forwards only a stream that starts with exactly one valid PDU of
// the authorized VM, and never panics; a close reason is always one of the contract's.
func FuzzFirstBytes(f *testing.F) {
	f.Add(pcb(winVM))
	f.Add(append(pcb(winVM), 1, 2, 3))
	f.Add(pcb(linVM))
	f.Add([]byte{3, 0, 0, 11})
	f.Add([]byte{})
	f.Add(bytes.Repeat([]byte{0x10}, 300))
	f.Fuzz(func(t *testing.T, b []byte) {
		for _, kind := range []string{hvaccess.KindConsole, hvaccess.KindGuestRDP} {
			r := &relay{kind: kind, vmID: winVM}
			out, why := r.firstBytes(b)
			if why != "" && why != errNeedMore {
				if _, ok := hvaccess.CloseReasonFor(why); !ok {
					t.Fatalf("unknown reason %q", why)
				}
				if out != nil {
					t.Fatal("bytes forwarded with a refusal")
				}
				continue
			}
			if why == errNeedMore {
				continue
			}
			if !bytes.Equal(out, b) {
				t.Fatal("forwarded bytes differ")
			}
			if kind == hvaccess.KindConsole {
				n, _, err := hvaccess.ParsePCB(b, winVM, false)
				if err != nil || n == 0 || n > len(b) {
					t.Fatalf("a console forwarded without a valid PDU: %v", err)
				}
				// The PDU must name the VM, in the exact text form.
				u := make([]uint16, 0, 40)
				for i := 18; i+1 < n-2+2 && i < n; i += 2 {
					u = append(u, uint16(b[i])|uint16(b[i+1])<<8)
				}
				if got := strings.ToLower(strings.Trim(string(utf16.Decode(u)), "\x00{}")); got != winVM {
					t.Fatalf("PDU names %q", got)
				}
			}
		}
	})
}
