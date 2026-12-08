package hvssh

import (
	"bytes"
	"go/ast"
	"go/parser"
	"go/printer"
	"go/token"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

// sources parses every non-test Go file of the package.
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
	if len(out) < 3 {
		t.Fatalf("found %d source files", len(out))
	}
	return out
}

func printed(n ast.Node) string {
	var b bytes.Buffer
	_ = printer.Fprint(&b, token.NewFileSet(), n)
	return b.String()
}

// No name resolution, no listener and no dial of its own: the only connection is the one hvrelay.DialLiteral makes of a proven
// literal address (plan section 5.2 rule 5). A hostname dial (ssh.Dial resolves names), a resolver, a Listen or a process start
// fails the build.
func TestNoResolverNoListenerNoDialOfItsOwn(t *testing.T) {
	banned := regexp.MustCompile(`^(Resolver|DefaultResolver|LookupHost|LookupIP|LookupAddr|LookupCNAME|LookupPort|LookupSRV|LookupMX|LookupNS|LookupTXT|LookupNetIP|ResolveTCPAddr|ResolveUDPAddr|ResolveIPAddr|Dial|DialTimeout|DialTCP|DialUDP|DialIP|DialUnix|DialContext|Listen|ListenTCP|ListenUDP|ListenIP|ListenUnix|ListenPacket|ParseIP|ParseCIDR|SplitHostPort|JoinHostPort|ListenTCP)$`)
	forbiddenImports := map[string]bool{
		"net/http": true, "net/rpc": true, "net/smtp": true, "net/url": true, "crypto/tls": true, "os/exec": true,
		"github.com/miekg/dns": true, "golang.org/x/net/proxy": true,
	}
	for name, f := range sources(t) {
		for _, imp := range f.Imports {
			if p := strings.Trim(imp.Path.Value, `"`); forbiddenImports[p] {
				t.Errorf("%s imports %s", name, p)
			}
		}
		ast.Inspect(f, func(n ast.Node) bool {
			switch x := n.(type) {
			case *ast.SelectorExpr:
				if id, ok := x.X.(*ast.Ident); ok && (id.Name == "net" || id.Name == "ssh") && banned.MatchString(x.Sel.Name) {
					t.Errorf("%s: %s.%s", name, id.Name, x.Sel.Name)
				}
				if x.Sel.Name == "Listen" || x.Sel.Name == "Accept" || x.Sel.Name == "LookupHost" || x.Sel.Name == "LookupIPAddr" {
					t.Errorf("%s: .%s", name, x.Sel.Name)
				}
			case *ast.CompositeLit:
				if sel, ok := x.Type.(*ast.SelectorExpr); ok && sel.Sel.Name == "Resolver" {
					t.Errorf("%s: a Resolver", name)
				}
			}
			return true
		})
	}
	// The default dial is the relay's literal one.
	if b, err := filepath.Glob("hvssh.go"); err != nil || len(b) != 1 {
		t.Fatal("hvssh.go is missing")
	}
	found := false
	ast.Inspect(sources(t)["hvssh.go"], func(n ast.Node) bool {
		if a, ok := n.(*ast.AssignStmt); ok && len(a.Lhs) == 1 && printed(a.Lhs[0]) == "cfg.DialTarget" && printed(a.Rhs[0]) == "hvrelay.DialLiteral" {
			found = true
		}
		return true
	})
	if !found {
		t.Error("the default DialTarget is not hvrelay.DialLiteral")
	}
}

// No secret is part of a command line: the command argument of runIn, elevated and writeRoot is built from fixed text and the install's
// own identifiers, never from a password, a key, the sudo password or the token. They go as standard input only.
func TestNoSecretInACommandLine(t *testing.T) {
	secret := map[string]bool{"token": true, "Token": true, "Password": true, "Passphrase": true, "sudoPw": true, "Key": true, "Sudo": true, "pw": true, "content": true, "payload": true}
	arg := map[string]int{"runIn": 2, "elevated": 0, "writeRoot": 1}
	calls := 0
	for name, f := range sources(t) {
		ast.Inspect(f, func(n ast.Node) bool {
			c, ok := n.(*ast.CallExpr)
			if !ok {
				return true
			}
			var fn string
			switch x := c.Fun.(type) {
			case *ast.Ident:
				fn = x.Name
			case *ast.SelectorExpr:
				fn = x.Sel.Name
			}
			i, watched := arg[fn]
			if !watched || i >= len(c.Args) {
				return true
			}
			calls++
			ast.Inspect(c.Args[i], func(n ast.Node) bool {
				if id, ok := n.(*ast.Ident); ok && secret[id.Name] {
					t.Errorf("%s: the command of %s is built from %s", name, fn, printed(c.Args[i]))
				}
				return true
			})
			return true
		})
	}
	if calls < 8 {
		t.Errorf("only %d commands were checked", calls)
	}
}

// No log call has a password, a key, the token or a library's raw message among its values: every value is a short safe name, or text
// that went through the scrubber.
func TestLogCallsCarryNoSecret(t *testing.T) {
	allowed := regexp.MustCompile(`^(name|proof\.VMName|s\.proof\.VMName|res\.Code|code|n|idEight\(p\.InstallID\)|sc\.text\(err\.Error\(\)\)|"[^"]*")$`)
	calls := 0
	for name, f := range sources(t) {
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
			case "Info", "Warn", "Error", "Debug":
			default:
				return true
			}
			if x, ok := sel.X.(*ast.SelectorExpr); !ok || x.Sel.Name != "Log" {
				return true
			}
			calls++
			for _, a := range c.Args {
				if text := printed(a); !allowed.MatchString(text) {
					t.Errorf("%s: a log call passes %s", name, text)
				}
			}
			return true
		})
	}
	if calls < 5 {
		t.Errorf("only %d log calls were checked", calls)
	}
}
