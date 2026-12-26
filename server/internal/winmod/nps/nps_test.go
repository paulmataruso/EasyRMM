package nps

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

func catalog(t *testing.T) *winmod.Catalog {
	t.Helper()
	c, err := winmod.NewCatalog(Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// Every pin matches its script, every script is in the catalog, and every action only reads, behind nps.view.
func TestCatalog(t *testing.T) {
	c := catalog(t)
	files, err := os.ReadDir("scripts")
	if err != nil {
		t.Fatal(err)
	}
	for _, f := range files {
		name := "nps." + strings.TrimSuffix(f.Name(), ".ps1")
		a, ok := c.Lookup(name)
		if !ok {
			t.Errorf("%s is not in the catalog", f.Name())
			continue
		}
		if agentproto.HashScript(a.Script) != a.ScriptSHA256 {
			t.Errorf("%s: pin does not match", name)
		}
		if a.Permission != "nps.view" || a.Changes || a.Destructive {
			t.Errorf("%s: a read is nps.view and changes nothing", name)
		}
	}
	if len(files) != len(c.Actions()) || len(pins) != len(files) {
		t.Errorf("%d scripts, %d actions, %d pins", len(files), len(c.Actions()), len(pins))
	}
}

func result(data string) string {
	return winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + data + `,"error":null}`
}

// A shared secret in a result, under any name, makes the whole result refused: nothing of it is stored.
func TestSecretFieldsAreRefused(t *testing.T) {
	c := catalog(t)
	for action, data := range map[string]string{
		"nps.clients":  `{"clients":[{"name":"a","address":"192.0.2.1","enabled":true,"vendor":"","requireAuthenticator":false,"sharedSecret":"x"}],"truncated":false}`,
		"nps.policies": `{"networkPolicies":[],"requestPolicies":[],"serverGroups":[{"name":"g","servers":[{"address":"192.0.2.1","authPort":1812,"accountingPort":1813,"priority":1,"weight":50,"authenticationSecret":"x"}]}],"truncated":false}`,
		"nps.status":   `{"serviceState":"running","sqlConnection":"Password=x"}`,
	} {
		a, _ := c.Lookup(action)
		if _, err := a.ParseResult(result(data)); err == nil {
			t.Errorf("%s: a result with a secret field was accepted", action)
		}
	}
}

func TestPlainConditions(t *testing.T) {
	for in, want := range map[string]string{
		`USERNTGROUPS("CONTOSO\VPN Users;CONTOSO\Staff")`: `User group: CONTOSO\VPN Users or CONTOSO\Staff`,
		`NTGROUPS("CONTOSO\VPN Users")`:                   `Windows group: CONTOSO\VPN Users`,
		`MATCH("NAS-Port-Type=^5$")`:                      "NAS port type: Virtual (VPN)",
		`MATCH("NAS-Port-Type=^19$|^15$")`:                "NAS port type: Wireless (Wi-Fi) or Ethernet",
		`MATCH("NAS-Port-Type=^99$")`:                     "NAS port type: ^99$",
		`MATCH("NAS-Identifier=^nas01$")`:                 "NAS identifier: nas01",
		`MATCH("Calling-Station-Id=^00-11")`:              "Calling station matches ^00-11",
		`MATCH("Something-New=x")`:                        "Something-New matches x",
		`TIMEOFDAY("` + allWeek + `")`:                    "Day and time: any",
		`TIMEOFDAY("1 09:00-17:00")`:                      "Day and time: limited to set hours",
		`MATCH("no-equals")`:                              `MATCH("no-equals")`,
		`NEWKIND("x")`:                                    `NEWKIND("x")`,
		`not a condition`:                                 `not a condition`,
	} {
		if got := plainCondition(in); got != want {
			t.Errorf("plainCondition(%q) = %q, want %q", in, got, want)
		}
	}
}

// A known reason code gets the plain text, an unknown one keeps the event's own.
func TestReasonText(t *testing.T) {
	a, _ := catalog(t).Lookup("nps.events")
	one := func(code, reason string) string {
		return `{"time":"2026-11-26T10:00:00Z","granted":false,"user":"u","client":"","clientAddress":"","portType":"","callingStation":"","requestPolicy":"","policy":"","authType":"","reasonCode":` + code + `,"reason":"` + reason + `"}`
	}
	res, err := a.ParseResult(result(`{"auditSuccess":true,"auditFailure":null,"events":[` + one("48", "as logged") + `,` + one("999", "kept") + `]}`))
	if err != nil {
		t.Fatal(err)
	}
	got := string(res.Data)
	if !strings.Contains(got, "No network policy matched the request.") || !strings.Contains(got, `"reason":"kept"`) || strings.Contains(got, "as logged") {
		t.Errorf("%s", got)
	}
}

// TestScriptsOnAStandInServer runs every script under PowerShell 7 over a made-up configuration that holds shared
// secrets and a SQL password: each answers in its schema and none of the secrets is anywhere in the output. It is
// skipped where pwsh is not installed, and on Windows, where the stand-ins would not replace the real commands' paths.
func TestScriptsOnAStandInServer(t *testing.T) {
	pwsh, err := exec.LookPath("pwsh")
	if err != nil || runtime.GOOS == "windows" {
		t.Skip("needs pwsh on a computer that is not Windows")
	}
	runner, err := filepath.Abs("../../../../scripts/ci/winmod-nps/run.ps1")
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]string{
		"nps.status":   `"fileLogging":true`,
		"nps.clients":  `"name":"ap-floor1","address":"198.51.100.10","enabled":true,"vendor":"RADIUS Standard"`,
		"nps.policies": `"processing":"forward","serverGroup":"Partner RADIUS"`,
		"nps.events":   `"user":"CONTOSO\\jsmith"`,
	}
	for _, a := range Actions() {
		t.Run(a.Name, func(t *testing.T) {
			path, err := filepath.Abs(filepath.Join("scripts", strings.TrimPrefix(a.Name, "nps.")+".ps1"))
			if err != nil {
				t.Fatal(err)
			}
			ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
			defer cancel()
			cmd := exec.CommandContext(ctx, pwsh, "-NoProfile", "-NonInteractive", "-File", runner, "-Script", path) //nolint:gosec // G204: pwsh and files of this package
			cmd.Stdin = strings.NewReader("{}")
			out, err := cmd.CombinedOutput()
			if err != nil {
				t.Fatalf("%v\n%s", err, out)
			}
			if strings.Contains(string(out), "SECRET") {
				t.Fatalf("a secret reached the output:\n%s", out)
			}
			res, err := a.ParseResult(string(out))
			if err != nil || !res.OK {
				t.Fatalf("not a successful result: %v\n%s", err, out)
			}
			if !strings.Contains(string(out), want[a.Name]) {
				t.Errorf("want %s in:\n%s", want[a.Name], out)
			}
		})
	}
}
