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

// The catalog is ADR-0115 section 9's rows: three reads for hyperv.view; the grant, the copy's three requests and the removal at tier 3 for
// hyperv.trust.
func TestTheCatalogIsTheADRs(t *testing.T) {
	all := byName(t)
	if len(all) != 8 || len(pins) != 8 {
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
	for _, name := range []string{ReceiveAction, SendAction, ImportAction, RemoveAction} {
		a := all[name]
		if a.Permission != rbac.PermHyperVTrust || !a.Changes || !a.Destructive || !a.NeedsStepUp() || a.Freshness != 0 {
			t.Errorf("%s: %s changes %v destructive %v", name, a.Permission, a.Changes, a.Destructive)
		}
		for _, p := range a.Params {
			// The one-time key, the envelope and the guardian's name are the server's; a caller sends none of them.
			if n := strings.ToLower(p.Name); strings.Contains(n, "key") || strings.Contains(n, "envelope") || p.Name == "guardianName" {
				t.Errorf("%s declares %q", name, p.Name)
			}
		}
	}
	r, s, im, rm := all[ReceiveAction], all[SendAction], all[ImportAction], all[RemoveAction]
	if r.Operation != KindReceive || r.Subject != "sourceName" || r.Control != "" || r.Pair != nil {
		t.Errorf("receive: operation %q subject %q control %q", r.Operation, r.Subject, r.Control)
	}
	// The send starts nothing on its host and is kept no longer than its envelope: the envelope is withheld and never audited.
	if s.Operation != "" || !s.Gated || !s.SubjectIsDeviceName || s.Keep != EnvelopeKeep || !slices.Equal(s.Withheld, []string{EnvelopeField}) ||
		slices.Contains(s.AuditFromResult, EnvelopeField) || !slices.Contains(s.AuditFromResult, "envelopeSha256") || !slices.Contains(s.AuditFromResult, "envelopeLength") {
		t.Errorf("send: operation %q gated %v keep %v withheld %v audit %v", s.Operation, s.Gated, s.Keep, s.Withheld, s.AuditFromResult)
	}
	if im.Control != winmod.ControlGuardianImport || im.Subject != "sourceName" || im.Keep != EnvelopeKeep || im.Operation != "" {
		t.Errorf("import: control %q subject %q keep %v", im.Control, im.Subject, im.Keep)
	}
	if !rm.SubjectIsDeviceName || rm.Operation != "" || !slices.Contains(rm.Invalidates, GuardiansAction) {
		t.Errorf("remove: device subject %v operation %q", rm.SubjectIsDeviceName, rm.Operation)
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
		const from, to = "# ==== guardians (W3-6a, W3-6b)", "# ==== end of the shared block ===="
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

// A private key leaves a host only in the guardian copy's envelope (W3-6b): the W3-6a scripts and the steps file export a guardian's public
// part only and read a key's export policy, never the key. The one PFX is made in memory by New-GdEnvelope, which only guardian_send calls,
// and is encrypted at once; nothing writes a key, a password or a PFX to a file or prints one; the import never lets a key be exported again.
func TestPrivateKeysLeaveOnlyInTheEnvelope(t *testing.T) {
	bad := regexp.MustCompile(`(?i)Export-PfxCertificate|\.Export\(|ExportPkcs8|ExportRSAPrivateKey|ExportCspBlob|Pfx|X509ContentType|ExportParameters\(\$true\)`)
	for _, f := range []string{"src/steps.psm1", "src/vm_tpm_status.body", "src/host_guardians.body", "src/guardian_export_public.body", "src/vm_tpm_grant_host.body",
		"src/guardian_receive.body", "src/guardian_import.body", "src/guardian_remove.body", "src/guardian_send.body"} {
		if m := bad.FindString(readFile(t, f)); m != "" {
			t.Errorf("%s uses %q", f, m)
		}
	}
	if !strings.Contains(readFile(t, "src/guardian_export_public.body"), "HgsClient\\Export-HgsGuardian -InputObject $g -Path $file") {
		t.Error("the export is not Export-HgsGuardian of the local guardian into EasyRMM's own file")
	}
	lib := readFile(t, "src/lib.txt")
	envelope := lib[strings.Index(lib, "function New-GdEnvelope("):strings.Index(lib, "function Get-GdEnvelopeNo(")]
	if strings.Count(lib, "X509ContentType]::Pkcs12") != 1 || !strings.Contains(envelope, "$coll.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pkcs12, $pw)") {
		t.Error("the PFX is not made once, in New-GdEnvelope")
	}
	if strings.Contains(lib, "ExportParameters($true)") || regexp.MustCompile(`(?i)Write-Host|Write-Output|Write-Verbose|Write-Debug|Write-Information|Start-Transcript|Out-File|Set-Content|Add-Content|WriteAllBytes|WriteAllText|Export-Clixml`).MatchString(envelope+lib[strings.Index(lib, "function Open-GdEnvelope("):]) {
		t.Error("a private key, a password or a PFX may be exported, printed or written")
	}
	// The PFX and the keys are cleared as soon as they are used.
	for _, want := range []string{"[Array]::Clear($pfx, 0, $pfx.Length)", "[Array]::Clear($plain, 0, $plain.Length)", "[Array]::Clear($keys, 0, $keys.Length)"} {
		if !strings.Contains(envelope, want) {
			t.Errorf("New-GdEnvelope does not %s", want)
		}
	}
	for f, n := range map[string]int{"src/guardian_send.body": 1, "src/guardian_import.body": 0, "src/guardian_receive.body": 0, "src/guardian_remove.body": 0, "src/steps.psm1": 0} {
		if got := strings.Count(readFile(t, f), "New-GdEnvelope "); got != n {
			t.Errorf("%s calls New-GdEnvelope %d times", f, got)
		}
	}
	// AES-256-CBC with HMAC-SHA-256, encrypt then MAC, the keys wrapped with RSA-OAEP-SHA-256; the MAC is checked before anything is decrypted.
	for _, want := range []string{"CipherMode]::CBC", "KeySize = 256", "HMACSHA256", "RSAEncryptionPadding]::OaepSHA256"} {
		if !strings.Contains(lib, want) {
			t.Errorf("the envelope does not use %s", want)
		}
	}
	open := lib[strings.Index(lib, "function Open-GdEnvelope("):strings.Index(lib, "function Read-GdEnvelopeHeader(")]
	if mac, dec := strings.Index(open, "Test-GdSameBytes (Get-GdMac"), strings.Index(open, "CreateDecryptor"); mac < 0 || dec < mac {
		t.Error("the MAC is not checked before the envelope is decrypted")
	}
	// The import persists the keys in the machine store and never marks them exportable; it refuses a key that is.
	imp := lib[strings.Index(lib, "function Import-GdPfx("):strings.Index(lib, "function Get-GdUsers(")]
	if !strings.Contains(imp, "X509KeyStorageFlags]::MachineKeySet -bor [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::PersistKeySet") ||
		strings.Contains(imp, "Exportable") || !strings.Contains(imp, "[int]$rk.Key.ExportPolicy -ne 0") {
		t.Error("the import may persist an exportable key")
	}
	// The one-time key: RSA 3072, machine store, no export policy, for decryption only.
	key := lib[strings.Index(lib, "function New-GdKey("):strings.Index(lib, "function Remove-GdKey(")]
	for _, want := range []string{"CngExportPolicies]::None", "CngKeyCreationOptions]::MachineKey", "CngKeyUsages]::Decryption", "GetBytes([int]3072)"} {
		if !strings.Contains(key, want) {
			t.Errorf("the one-time key is not made with %s", want)
		}
	}
}

// The receive's journal is the contract's: key (atomic, its Roll back deletes the key), await, forget_key; the body changes nothing before
// the journal exists, and only the steps make or delete the one-time key.
func TestReceiveSteps(t *testing.T) {
	body := readFile(t, "src/guardian_receive.body")
	for _, want := range []string{
		`@{ name = 'key'; title = 'Make a one-time key for the copy'; atomic = $true; rollback = 'delete_key' }`,
		`@{ name = 'await'; title = 'Wait for the other host''s guardian'; await = $true }`,
		`@{ name = 'forget_key'; title = 'Delete the one-time key'; atomic = $true }`,
		`Start-HvOperation 'guardian_receive' 'guardian_receive'`,
	} {
		if !strings.Contains(body, want) {
			t.Errorf("the receive's body has no %q", want)
		}
	}
	if strings.Contains(body, "New-GdKey") || strings.Contains(body, "New-HgsGuardian") {
		t.Error("the body changes the host before its journal entry exists")
	}
	steps := readFile(t, "src/steps.psm1")
	for _, fn := range []string{"Invoke-Step-guardian_receive-key", "Test-Step-guardian_receive-key", "Test-Step-guardian_receive-await",
		"Invoke-Step-guardian_receive-forget_key", "Test-Step-guardian_receive-forget_key", "Undo-delete_key", "Get-Safe-guardian_receive"} {
		if !strings.Contains(steps, "function "+fn+"(") {
			t.Errorf("the steps file has no %s", fn)
		}
	}
	if strings.Contains(steps, "function Invoke-Step-guardian_receive-await(") {
		t.Error("the await step starts work")
	}
	// The key's name is the one ops/src/lib.txt deletes when the entry is released or closed (Remove-OpEntryKeys).
	if !strings.Contains(readFile(t, "src/lib.txt"), `function Get-GdKeyName([string]$OpId) { return ('EasyRMM-guardian-receive-' + $OpId) }`) ||
		!strings.Contains(readFile(t, "../ops/src/lib.txt"), `$want = 'EasyRMM-' + ([string]$E.kind).Replace('_', '-') + '-' + [string]$E.opId`) {
		t.Error("the one-time key's name is not the one a release deletes")
	}
}

// The import runs under the journal's mutex from the check of the receive to the last write, so a release (op_pair_end) and an import
// never pass at once.
func TestImportHoldsTheJournal(t *testing.T) {
	lib := readFile(t, "src/lib.txt")
	imp := lib[strings.Index(lib, "function Import-GdCopy("):strings.Index(lib, "function Remove-GdAdded(")]
	lock, read, unlock := strings.Index(imp, "$mx = Lock-OpJournal"), strings.Index(imp, "Read-OpEntry $id"), strings.Index(imp, "finally { Unlock-OpJournal $mx }")
	if lock < 0 || read < lock || unlock < strings.Index(imp, "Write-OpEntry $e") {
		t.Error("the import does not hold the journal's mutex")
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

// Every refusal code the steps file and the copy's scripts print has a sentence in the console's tables, but protector_changed, which only
// the journal shows (its message is the text).
func TestEveryStepRefusalHasAText(t *testing.T) {
	all := ""
	for _, area := range []string{"guardian", "core", "hostops"} {
		all += readFile(t, "../../../../../web/src/pages/devices/modules/hyperv/"+area+"/refusals.ts")
	}
	journalOnly := map[string]bool{"protector_changed": true}
	src := readFile(t, "src/steps.psm1")
	for _, f := range []string{"src/lib.txt", "src/guardian_receive.body", "src/guardian_send.body", "src/guardian_import.body", "src/guardian_remove.body"} {
		src += readFile(t, f)
	}
	for _, m := range regexp.MustCompile(`Stop-With\s+'([a-z][a-z0-9_]*)'`).FindAllStringSubmatch(src, -1) {
		if journalOnly[m[1]] {
			continue
		}
		if !regexp.MustCompile(`(?m)^\s*` + m[1] + `:\s*"`).MatchString(all) {
			t.Errorf("the refusal %q has no text in the console's tables", m[1])
		}
	}
}

// The reads' results are strict, and real outputs from the lab (HV1 and HV2, W3-6a and W3-6b; names scrubbed) decode.
func TestRealOutputsDecode(t *testing.T) {
	all := byName(t)
	for file, action := range map[string]string{
		"testdata/vm_tpm_status_local.json":    StatusAction,
		"testdata/vm_tpm_status_granted.json":  StatusAction,
		"testdata/host_guardians_local.json":   GuardiansAction,
		"testdata/guardian_export_public.json": ExportAction,
		// W3-6b: HV-A's guardian copied to HV-B (the send's real envelope is left out of the fixture: a same-length stand-in).
		"testdata/guardian_receive_started.json":    ReceiveAction,
		"testdata/guardian_send.json":               SendAction,
		"testdata/guardian_import.json":             ImportAction,
		"testdata/guardian_remove.json":             RemoveAction,
		"testdata/vm_tpm_status_copied_before.json": StatusAction,
		"testdata/vm_tpm_status_copied_after.json":  StatusAction,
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
	// The copy of a VM's configuration on HV-B could not be opened there before the import, and could after it.
	for file, want := range map[string]bool{"testdata/vm_tpm_status_copied_before.json": false, "testdata/vm_tpm_status_copied_after.json": true} {
		var st TPMStatus
		if err := json.Unmarshal([]byte(readFile(t, file)), &st); err != nil {
			t.Fatal(err)
		}
		if st.HostCanOpen == nil || *st.HostCanOpen != want || st.Protector.Owner == nil || st.Protector.Owner.EncryptionKeyHere != want {
			t.Errorf("%s: can open %v, owner %+v", file, st.HostCanOpen, st.Protector.Owner)
		}
	}
	var imported Imported
	if err := json.Unmarshal([]byte(readFile(t, "testdata/guardian_import.json")), &imported); err != nil {
		t.Fatal(err)
	}
	if imported.Exportable || !imported.KeyDeleted || imported.CertificatesAdded != 2 {
		t.Errorf("the import reads as %+v", imported)
	}
	if _, err := all[StatusAction].ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":{"vmId":"x","extra":1},"error":null}`); err == nil {
		t.Error("an unknown field was accepted")
	}
}
