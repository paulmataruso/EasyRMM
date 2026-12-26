package guardian

import (
	"bytes"
	"encoding/json"
	"os"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

func readFile(t *testing.T, name string) string {
	t.Helper()
	b, err := os.ReadFile(name) //nolint:gosec // the package's own sources
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func byName(t *testing.T) map[string]winmod.Action {
	t.Helper()
	m := map[string]winmod.Action{}
	for _, a := range Actions() {
		m[a.Name] = a
	}
	return m
}

// The catalog is ADR-0115 section 9's rows: three reads for hyperv.view, and the grant at tier 3 for hyperv.trust, an operation.
func TestTheCatalogIsTheADRs(t *testing.T) {
	all := byName(t)
	if len(all) != 4 || len(pins) != 4 {
		t.Fatalf("%d actions, %d pins", len(all), len(pins))
	}
	for _, name := range []string{StatusAction, GuardiansAction, ExportAction} {
		a := all[name]
		if a.Permission != rbac.PermHyperVView || a.Changes || a.NeedsConfirm() || a.Operation != "" || a.Freshness != time.Minute {
			t.Errorf("%s: %s changes %v confirm %v operation %q fresh %v", name, a.Permission, a.Changes, a.NeedsConfirm(), a.Operation, a.Freshness)
		}
	}
	g := all[GrantAction]
	if g.Permission != rbac.PermHyperVTrust || !g.Changes || !g.Destructive || g.Subject != "vmName" || g.Operation != KindGrant || g.Guard == nil {
		t.Errorf("grant: %s changes %v destructive %v subject %q operation %q", g.Permission, g.Changes, g.Destructive, g.Subject, g.Operation)
	}
	for _, p := range g.Params {
		// The guardian is the server's to inject; a caller never sends it.
		if strings.HasPrefix(p.Name, "_") || strings.Contains(strings.ToLower(p.Name), "guardian") {
			t.Errorf("the grant declares %q", p.Name)
		}
	}
	for _, drop := range []string{StatusAction, GuardiansAction} {
		if !slices.Contains(g.Invalidates, drop) {
			t.Errorf("a grant does not drop %s", drop)
		}
	}
	for name, a := range all {
		if agentproto.HashScript(a.Script) != a.ScriptSHA256 {
			t.Errorf("%s: run gen.sh and review pins.go", name)
		}
	}
}

// The steps file cannot see the scripts' library, and the scripts cannot see the steps file: the guardian helpers are in both.
func TestSharedBlockIsIdentical(t *testing.T) {
	block := func(text string) string {
		const from, to = "# ==== guardians (W3-6a)", "# ==== end of the shared block ===="
		i, j := strings.Index(text, from), strings.Index(text, to)
		if i < 0 || j < i {
			t.Fatal("a file has no shared block")
		}
		return text[i : j+len(to)]
	}
	if block(readFile(t, "src/lib.txt")) != block(readFile(t, "src/steps.psm1")) {
		t.Fatal("the shared block of src/lib.txt and src/steps.psm1 differ")
	}
}

// No private key leaves a host and nothing exports one: the scripts export a guardian's public part only, read a key's export policy and
// never the key, and never name a PFX.
func TestNoPrivateKeyIsExported(t *testing.T) {
	bad := regexp.MustCompile(`(?i)Export-PfxCertificate|\.Export\(|ExportParameters|ExportPkcs8|ExportRSAPrivateKey|ExportCspBlob|Pfx|X509ContentType`)
	for _, f := range []string{"src/lib.txt", "src/steps.psm1", "src/vm_tpm_status.body", "src/host_guardians.body", "src/guardian_export_public.body", "src/vm_tpm_grant_host.body"} {
		if m := bad.FindString(readFile(t, f)); m != "" {
			t.Errorf("%s uses %q", f, m)
		}
	}
	if !strings.Contains(readFile(t, "src/guardian_export_public.body"), "HgsClient\\Export-HgsGuardian -InputObject $g -Path $file") {
		t.Error("the export is not Export-HgsGuardian of the local guardian into EasyRMM's own file")
	}
}

// The grant's journal is the contract's: three steps, the import ends the operation on a failure, the grant is atomic and puts the saved
// protector back, and the key protector is set only in the grant step, while the VM is off.
func TestGrantSteps(t *testing.T) {
	body := readFile(t, "src/vm_tpm_grant_host.body")
	for _, want := range []string{
		`@{ name = 'import_guardian'; title = 'Add the other host''s guardian (its public part)'; atomic = $true; onFail = 'end'; rollback = 'remove_guardian' }`,
		`@{ name = 'grant'; title = 'Let the other host open the TPM'; atomic = $true; rollback = 'restore_protector' }`,
		`@{ name = 'start'; title = 'Start the virtual machine'; atomic = $true }`,
		`Start-HvOperation 'tpm_grant' 'vm_tpm_grant_host'`,
		"Assert-VmOff $vm",
	} {
		if !strings.Contains(body, want) {
			t.Errorf("the grant's body has no %q", want)
		}
	}
	if strings.Contains(body, "Set-VMKeyProtector") || strings.Contains(body, "Import-HgsGuardian") {
		t.Error("the body changes the host before its journal entry exists")
	}
	steps := readFile(t, "src/steps.psm1")
	for _, fn := range []string{"Invoke-Step-tpm_grant-import_guardian", "Test-Step-tpm_grant-import_guardian", "Invoke-Step-tpm_grant-grant",
		"Test-Step-tpm_grant-grant", "Invoke-Step-tpm_grant-start", "Test-Step-tpm_grant-start", "Undo-remove_guardian", "Undo-restore_protector", "Get-Safe-tpm_grant"} {
		if !strings.Contains(steps, "function "+fn+"(") {
			t.Errorf("the steps file has no %s", fn)
		}
	}
	// Set-VMKeyProtector is called twice: the grant, and its Roll back.
	if n := strings.Count(steps, `Hyper-V\Set-VMKeyProtector -VM $vm -KeyProtector`); n != 2 {
		t.Errorf("Set-VMKeyProtector is called %d times", n)
	}
	// The saved bytes are written before the new protector is made, and the new one's SHA-256 before it is set.
	grant := steps[strings.Index(steps, "function Invoke-Step-tpm_grant-grant("):strings.Index(steps, "function Undo-restore_protector(")]
	save, made, granted, set := strings.Index(grant, "Save-GdSaved $E $bytes"), strings.Index(grant, "Grant-HgsKeyProtectorAccess"),
		strings.Index(grant, "Set-Prop $E.params 'grantedSha256'"), strings.Index(grant, `Hyper-V\Set-VMKeyProtector`)
	if save < 0 || made < save || granted < made || set < granted {
		t.Errorf("the grant step's order is wrong: save %d, grant %d, sha %d, set %d", save, made, granted, set)
	}
	// Remove-HgsGuardian writes a $null to the pipeline (found on HV2): every call drops it, so no step or Undo returns it with its result.
	// The import's own check removes what it imported by name when it is not the journal's guardian (Remove-GdOwnGuardian would keep it).
	if n, dropped := strings.Count(steps, `HgsClient\Remove-HgsGuardian`), strings.Count(steps, `$null = HgsClient\Remove-HgsGuardian`); n != 2 || dropped != n {
		t.Errorf("Remove-HgsGuardian: %d calls, %d with their output dropped", n, dropped)
	}
	imp := steps[strings.Index(steps, "function Invoke-Step-tpm_grant-import_guardian("):strings.Index(steps, "function Undo-remove_guardian(")]
	mismatch := imp[strings.Index(imp, "if ($null -eq (Get-GdOwnGuardian $E))"):]
	if strings.Index(mismatch, `Remove-HgsGuardian -Name $name`) < 0 || strings.Index(mismatch, `Remove-HgsGuardian -Name $name`) > strings.Index(mismatch, "Stop-With 'guardian_mismatch'") {
		t.Error("an import that is not the other host's guardian is not removed before the refusal")
	}
	// The HGS client is asked for the guardians only when their store exists (a host that never had one may not have it).
	for _, f := range []string{"src/lib.txt", "src/steps.psm1", "src/host_guardians.body"} {
		if n := strings.Count(readFile(t, f), `HgsClient\Get-HgsGuardian`); n > 1 {
			t.Errorf("%s asks for the guardians %d times outside Get-GdGuardianList", f, n-1)
		}
	}
	// Roll back never puts old bytes on a protector Hyper-V has given new ones: it refuses protector_changed.
	undo := steps[strings.Index(steps, "function Undo-restore_protector("):strings.Index(steps, "# ---- start:")]
	if !strings.Contains(undo, "Stop-With 'protector_changed'") || strings.Index(undo, "protector_changed") > strings.Index(undo, "Set-VMKeyProtector") {
		t.Error("Roll back does not check the protector before it sets the saved one")
	}
}

// Every refusal code the steps file prints has a sentence in the console's tables, but protector_changed, which only the journal shows (its
// message is the text).
func TestEveryStepRefusalHasAText(t *testing.T) {
	all := ""
	for _, area := range []string{"guardian", "core", "hostops"} {
		all += readFile(t, "../../../../../web/src/pages/devices/modules/hyperv/"+area+"/refusals.ts")
	}
	journalOnly := map[string]bool{"protector_changed": true}
	for _, m := range regexp.MustCompile(`Stop-With\s+'([a-z][a-z0-9_]*)'`).FindAllStringSubmatch(readFile(t, "src/steps.psm1"), -1) {
		if journalOnly[m[1]] {
			continue
		}
		if !regexp.MustCompile(`(?m)^\s*` + m[1] + `:\s*"`).MatchString(all) {
			t.Errorf("the refusal %q has no text in the console's tables", m[1])
		}
	}
}

// The reads' results are strict, and real outputs from the lab (HV1 and HV2, W3-6a; names scrubbed) decode.
func TestRealOutputsDecode(t *testing.T) {
	all := byName(t)
	for file, action := range map[string]string{
		"testdata/vm_tpm_status_local.json":    StatusAction,
		"testdata/vm_tpm_status_granted.json":  StatusAction,
		"testdata/host_guardians_local.json":   GuardiansAction,
		"testdata/guardian_export_public.json": ExportAction,
	} {
		var data bytes.Buffer
		if err := json.Compact(&data, []byte(readFile(t, file))); err != nil {
			t.Fatal(err)
		}
		res, err := all[action].ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + data.String() + `,"error":null}`)
		if err != nil || !res.OK {
			t.Errorf("%s: %v", file, err)
		}
	}
	var granted TPMStatus
	if err := json.Unmarshal([]byte(readFile(t, "testdata/vm_tpm_status_granted.json")), &granted); err != nil {
		t.Fatal(err)
	}
	if granted.Protector.Length != 9220 || len(granted.Protector.Guardians) != 1 || granted.Protector.Owner == nil || !granted.Protector.Owner.EncryptionKeyHere ||
		granted.Protector.Guardians[0].EncryptionKeyHere || granted.HostCanOpen == nil || !*granted.HostCanOpen {
		t.Errorf("the granted protector reads as %+v", granted.Protector)
	}
	if _, err := all[StatusAction].ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":{"vmId":"x","extra":1},"error":null}`); err == nil {
		t.Error("an unknown field was accepted")
	}
}
