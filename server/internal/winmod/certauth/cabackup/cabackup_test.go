package cabackup

import (
	"bytes"
	"crypto/ecdh"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/escrowcrypto"
	"github.com/paulmataruso/easyrmm/server/internal/cabackups"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

func mustTime(t *testing.T) time.Time {
	t.Helper()
	v, err := time.Parse(time.RFC3339, "2026-12-06T04:05:06.123Z")
	if err != nil {
		t.Fatal(err)
	}
	return v
}

func byName(t *testing.T) map[string]winmod.Action {
	t.Helper()
	out := map[string]winmod.Action{}
	for _, a := range Actions() {
		out[strings.TrimPrefix(a.Name, "certificate_authority.")] = a
	}
	return out
}

// Every action's pin is the SHA-256 of its script, and gen.sh builds exactly the committed files.
func TestPinsAndGenCheck(t *testing.T) {
	for name, a := range byName(t) {
		if got := agentproto.HashScript(a.Script); got != a.ScriptSHA256 || got != pins[name] {
			t.Errorf("%s: pin %q, script hashes to %q", name, a.ScriptSHA256, got)
		}
	}
	if len(pins) != len(Actions()) {
		t.Errorf("%d pins for %d actions", len(pins), len(Actions()))
	}
	if runtime.GOOS == "windows" {
		t.Skip("gen.sh --check runs on Linux (python writes CRLF on Windows)")
	}
	for _, tool := range []string{"bash", "python3", "sha256sum", "gofmt"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skip("no " + tool)
		}
	}
	if out, err := exec.Command("bash", "gen.sh", "--check").CombinedOutput(); err != nil { //nolint:gosec // the repository's own script
		t.Fatalf("gen.sh --check: %v\n%s", err, out)
	}
}

// The restore script carries the runner whose text is testdata/ca-restore-runner.txt, pinned by its SHA-256; the gate variant is the same
// text with only the test's function in it, and no script carries the gate.
func TestRunnerIsEmbeddedAndTheGateIsNot(t *testing.T) {
	run, err := os.ReadFile("testdata/ca-restore-runner.txt")
	if err != nil {
		t.Fatal(err)
	}
	gate, err := os.ReadFile("testdata/ca-restore-gate.txt")
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(run)
	if !strings.Contains(script("restore"), "$CaRunSha = '"+hex.EncodeToString(sum[:])+"'") {
		t.Error("the restore script does not carry the runner's SHA-256")
	}
	if !bytes.Contains(gate, []byte("Step-CaRestoreDb")) || !bytes.Contains(gate, run[:len(run)/2]) {
		t.Error("the gate variant is not the runner with the test function")
	}
	for _, n := range []string{"backup", "backup_verify", "backup_verify_key", "restore", "restore_status"} {
		if strings.Contains(script(n), ".hold") || strings.Contains(script(n), "CaDbOriginal") {
			t.Errorf("%s carries the test's gate", n)
		}
	}
	if bytes.Contains(run, []byte(".hold")) || bytes.Contains(run, []byte("CaDbOriginal")) {
		t.Error("the production runner carries the test's gate")
	}
	if !bytes.HasSuffix(run, []byte("Invoke-CaRestoreRunner $CaOpId\n")) {
		t.Error("the runner does not end with its call")
	}
}

func TestActionsShape(t *testing.T) {
	as := byName(t)
	if len(as) != 5 {
		t.Fatalf("%d actions", len(as))
	}
	for name, a := range as {
		if a.Module == "" || a.Platform != "" || a.Native != "" {
			t.Errorf("%s: module %q platform %q native %q", name, a.Module, a.Platform, a.Native)
		}
		for _, p := range a.Params {
			switch p.Type {
			case winmod.Text, winmod.Name, winmod.Int, winmod.Bool, winmod.Enum:
			default:
				t.Errorf("%s: parameter %s is %s", name, p.Name, p.Type)
			}
		}
	}
	if !as["restore"].Destructive || as["restore"].Subject != "device" || !as["restore"].SubjectIsDeviceName || !as["restore"].Changes {
		t.Error("restore is not tier 3 on the computer's name")
	}
	if as["backup"].Destructive || as["backup"].Changes || as["backup_verify"].Destructive || as["backup_verify"].Changes {
		t.Error("a backup or a check is not a change")
	}
	if as["restore_status"].Permission != rbac.PermCAView || as["restore_status"].OneAtATime != "" {
		t.Error("restore_status is a read of ca.view, outside the one-at-a-time group")
	}
	for _, n := range []string{"backup", "backup_verify", "backup_verify_key", "restore"} {
		if as[n].Permission != rbac.PermCAManage || as[n].OneAtATime == "" {
			t.Errorf("%s: permission %q, group %q", n, as[n].Permission, as[n].OneAtATime)
		}
	}
	if !as["backup"].Sensitive || as["backup"].SensitivePermission != rbac.PermCAManage {
		t.Error("the backup's result (the sealed password) is not sensitive")
	}
	// Only the key check takes the password, and as a secret; the backup takes a key only from the server.
	for n, a := range as {
		for _, p := range a.Params {
			if p.Secret != (n == "backup_verify_key" && p.Name == "password") {
				t.Errorf("%s: %s secret=%v", n, p.Name, p.Secret)
			}
		}
	}
	for _, n := range []string{"backup_verify", "backup_verify_key", "restore"} {
		if !slices.Equal(as[n].Inputs, Inputs()) {
			t.Errorf("%s inputs %v", n, as[n].Inputs)
		}
	}
	if len(as["backup"].Inputs) != 0 || len(as["restore_status"].Inputs) != 0 {
		t.Error("backup and restore_status take no inputs")
	}
}

// What the server sends (package cabackups) validates, and a request with a server-only parameter, or the computer's name wrong, does not.
func TestParametersTheServerSends(t *testing.T) {
	as := byName(t)
	thumb := strings.Repeat("ab", 20)
	good := map[string]string{
		"backup":            `{"caName":"Acme-CA","includeKey":true,"localCopies":1}`,
		"backup_verify":     `{"caName":"Acme-CA","includeKey":true,"thumbprint":"` + thumb + `","kind":"structure"}`,
		"backup_verify_key": `{"caName":"Acme-CA","includeKey":true,"thumbprint":"` + thumb + `","kind":"key","password":"x-y-z-1234"}`,
		"restore": `{"opId":"` + uuid.NewString() + `","caName":"Acme-CA","backupTime":"2026-12-06T04:05:06Z","device":"CA01","crlNumber":12,"maxCrlGap":500,` +
			`"caThumbprint":"` + thumb + `","osBuild":"10.0.26100","restoreConfig":true,"restoreTemplates":false,"ackOutside":false}`,
		"restore_status": `{"opId":"` + uuid.NewString() + `"}`,
	}
	for n, p := range good {
		if _, err := as[n].Validate(json.RawMessage(p)); err != nil {
			t.Errorf("%s: %v", n, err)
		}
	}
	for n, p := range map[string]string{
		"backup":         `{"caName":"Acme-CA"}`,                                                  // the key choice has no default
		"backup_verify":  `{"caName":"Acme-CA","includeKey":true,"thumbprint":"zz","kind":"key"}`, // not a hash
		"restore":        `{"caName":"Acme-CA"}`,
		"restore_status": `{"opId":"not-a-guid"}`,
	} {
		if _, err := as[n].Validate(json.RawMessage(p)); err == nil {
			t.Errorf("%s accepted %s", n, p)
		}
	}
	for _, k := range []string{cabackups.ParamCredentialKey, cabackups.ParamKnownRevocations, cabackups.ParamParts, cabackups.ParamCACertHashes} {
		if _, err := as["backup"].Validate(json.RawMessage(`{"caName":"A","includeKey":false,"` + k + `":1}`)); err == nil {
			t.Errorf("a request body may set %s", k)
		}
	}
}

// The Go types here and the server's are the same shape: every field of one is a field of the other, and what one writes the other reads
// strictly.
func TestContractWithTheService(t *testing.T) {
	tags := func(v any) []string {
		var out []string
		rt := reflect.TypeOf(v)
		for i := 0; i < rt.NumField(); i++ {
			out = append(out, strings.Split(rt.Field(i).Tag.Get("json"), ",")[0])
		}
		slices.Sort(out)
		return out
	}
	for _, c := range []struct {
		name string
		a, b any
	}{
		{"BackupResult", BackupResult{}, cabackups.BackupResult{}},
		{"Part", Part{}, cabackups.Part{}},
		{"SealedPassword", SealedPassword{}, cabackups.SealedPassword{}},
		{"VerifyResult", VerifyResult{}, cabackups.VerifyResult{}},
		{"VerifyCheck", VerifyCheck{}, cabackups.VerifyCheck{}},
		{"RestoreStatus", RestoreStatus{}, cabackups.RestoreStatus{}},
		{"RestoreStep", RestoreStep{}, cabackups.RestoreStep{}},
	} {
		if !slices.Equal(tags(c.a), tags(c.b)) {
			t.Errorf("%s: fields %v here, %v in the service", c.name, tags(c.a), tags(c.b))
		}
	}
	for a, b := range map[string]string{
		ActionBackup: cabackups.ActionBackup, ActionVerify: cabackups.ActionVerify, ActionVerifyKey: cabackups.ActionVerifyKey,
		ActionRestore: cabackups.ActionRestore, ActionRestoreState: cabackups.ActionRestoreState,
	} {
		if a != b {
			t.Errorf("action %s is %s in the service", a, b)
		}
	}
	// The parts the script makes are the names the service stores the inputs under (its prefix is "part-").
	for _, in := range Inputs() {
		if !strings.HasPrefix(in, "part-") || !agentproto.ValidFileName(strings.TrimPrefix(in, "part-")) {
			t.Errorf("input %q", in)
		}
	}
	sealed := &SealedPassword{CredentialID: uuid.New(), KeyID: uuid.New(), Enc: bytes.Repeat([]byte{1}, 32), CT: bytes.Repeat([]byte{2}, 40)}
	res := BackupResult{CAName: "A", CAType: "enterprise_root", CAThumbprint: "AB", CACertHashes: []string{"AB"}, IncludeKey: true, HostName: "h", OSBuild: "10.0.1",
		BackupTime: mustTime(t), Parts: []Part{{Name: PartDatabase, Kind: "database", Size: 5, SHA256: strings.Repeat("a", 64)}}, Password: sealed, Manifest: json.RawMessage(`{"a":1}`)}
	raw, err := json.Marshal(res)
	if err != nil {
		t.Fatal(err)
	}
	var theirs cabackups.BackupResult
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&theirs); err != nil {
		t.Fatal(err)
	}
	if theirs.Password == nil || theirs.Password.CredentialID != sealed.CredentialID || !bytes.Equal(theirs.Password.CT, sealed.CT) {
		t.Error("the sealed password does not cross")
	}
	// The script's own words for the steps and states are the ones the service reads.
	for _, s := range []string{"prepare", "collect", "safety_copy", "stop", "restore_db", "restore_config", "start", "reapply", "templates", "crl", "verify"} {
		if !strings.Contains(script("restore_status"), "'"+s+"'") {
			t.Errorf("the step %s is not in the journal's steps", s)
		}
	}
}

// What the scripts may use. The AD CS cmdlets are the two *-CARoleService ones and Get-/Add-CATemplate, with the reads of the CRL
// distribution points and the authority information access; certutil has the verbs -dump -CRL -getreg -importcert -revoke -ping (and
// -config to name the CA); reg.exe has export and import only. No other way to touch a CA, a key, or a certificate store is in them.
func TestAllowlist(t *testing.T) {
	entries, err := scriptFS.ReadDir("scripts")
	if err != nil {
		t.Fatal(err)
	}
	cmdlet := regexp.MustCompile(`\b(?:Get|Set|Add|Remove|Install|Uninstall|Import|Export|New|Publish|Revoke|Backup|Restore|Deny|Resubmit|Issue)-(?:CA|Adcs|Pfx|Certificate)[A-Za-z]*`)
	allowedCmd := []string{"Backup-CARoleService", "Restore-CARoleService", "Get-CATemplate", "Add-CATemplate", "Get-CACrlDistributionPoint", "Get-CAAuthorityInformationAccess"}
	verb := regexp.MustCompile(`@\('(-[A-Za-z]+)'`)
	allowedVerb := []string{"-config", "-dump", "-CRL", "-getreg", "-importcert", "-revoke", "-ping", "-view"}
	// A line that puts a certutil verb into an argument array ends the array's first element; -config and its value come first.
	configThen := regexp.MustCompile(`@\('-config', [^,]+, '(-[A-Za-z]+)'`)
	forbidden := []string{"-backupKey", "-restoreKey", "-exportPFX", "-importPFX", "-repairstore", "-delstore", "-addstore", "-deleteHelpText",
		"Invoke-Expression", "Uninstall-", "Install-Adcs", "Export-PfxCertificate", "Import-PfxCertificate", "Export-Certificate", "Import-Certificate",
		"Remove-Item Cert:", "Set-Content", "Out-File", "Write-Host", "Write-Output", "Write-Error", "Write-Warning", "Write-Verbose", "Start-Transcript"}
	regCall := regexp.MustCompile(`& reg\.exe ([a-z]+)`)
	for _, e := range entries {
		b, err := scriptFS.ReadFile("scripts/" + e.Name())
		if err != nil {
			t.Fatal(err)
		}
		s := string(b)
		for _, m := range cmdlet.FindAllString(s, -1) {
			if !slices.Contains(allowedCmd, m) && !strings.HasPrefix(m, "New-CaPart") && !strings.HasPrefix(m, "New-CaCheck") {
				t.Errorf("%s uses %s", e.Name(), m)
			}
		}
		for _, m := range verb.FindAllStringSubmatch(s, -1) {
			if !slices.Contains(allowedVerb, m[1]) {
				t.Errorf("%s names the certutil verb %s", e.Name(), m[1])
			}
		}
		for _, m := range configThen.FindAllStringSubmatch(s, -1) {
			if !slices.Contains(allowedVerb, m[1]) {
				t.Errorf("%s names the certutil verb %s", e.Name(), m[1])
			}
		}
		for _, m := range regCall.FindAllStringSubmatch(s, -1) {
			if m[1] != "export" && m[1] != "import" {
				t.Errorf("%s runs reg.exe %s", e.Name(), m[1])
			}
		}
		for _, f := range forbidden {
			if contains(s, f) {
				t.Errorf("%s contains %q", e.Name(), f)
			}
		}
	}
}

// The password never goes anywhere but into Backup-CARoleService (as a SecureString), the seal, and the scrubbing of an error text; it is
// never written, printed or returned. Every line of the backup and key-check bodies that names it is one of those.
func TestPasswordGoesOnlyWhereItShould(t *testing.T) {
	ok := []*regexp.Regexp{
		regexp.MustCompile(`^\$password = ''$`),
		regexp.MustCompile(`^\$password = New-CaPassword$`),
		regexp.MustCompile(`^\$secrets = @\(\$password\)$`),
		regexp.MustCompile(`^\$null = Backup-CARoleService -Path \$caDir -Password \(ConvertTo-CaSecure \$password\) -Force$`),
		regexp.MustCompile(`^if \(\$includeKey\) \{ \$data\['password'\] = New-CaSealedPassword .* \$password \}$`),
		regexp.MustCompile(`^\$pw = ''$`),
		regexp.MustCompile(`^\$pw = \[string\]\(Get-Prop \$p 'password'\)$`),
		regexp.MustCompile(`^if \(\$pw -eq ''\) \{ Stop-With .* \}$`),
		regexp.MustCompile(`^\$secrets = @\(\$pw\)$`),
		regexp.MustCompile(`^\$k = Test-CaKeyFile \$keyPath \$pw \(\[string\]\(Get-Prop \$p 'thumbprint'\)\)$`),
		regexp.MustCompile(`^Stop-ForCaError \$_ \$secrets$`),
	}
	for _, body := range []string{"backup", "backup_verify_key"} {
		b, err := os.ReadFile(filepath.Join("src", body+".body"))
		if err != nil {
			t.Fatal(err)
		}
		for _, line := range strings.Split(string(b), "\n") {
			l := strings.TrimSpace(line)
			if !strings.Contains(l, "$password") && !strings.Contains(l, "$pw") && !strings.Contains(l, "'password'") {
				continue
			}
			matched := false
			for _, re := range ok {
				if re.MatchString(l) {
					matched = true
				}
			}
			if !matched {
				t.Errorf("%s: a line names the password in a way not listed: %s", body, l)
			}
		}
	}
	// Nothing in the libraries writes a file with it either: the only text it reaches there is a SecureString, a seal and a scrub.
	lib, err := os.ReadFile("src/seal.txt")
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(lib), "WriteAllText") || strings.Contains(string(lib), "Out-File") {
		t.Error("the seal library writes a file")
	}
}

// The runner's decisions on a restart are the plan's boot table (section 5.4): written once here, so that a change to the runner's text is a
// change to this table too.
func TestBootTableIsInTheRunner(t *testing.T) {
	b, err := os.ReadFile("src/steps.txt")
	if err != nil {
		t.Fatal(err)
	}
	s := string(b)
	for _, want := range []string{
		"if ($first -eq 'prepare') { Stop-CaFailed",
		"if ($first -eq 'stop') { Stop-CaFailed",
		"if ($first -eq 'restore_db' -or $first -eq 'restore_config') { Invoke-CaRollback",
		"if ($null -ne (Get-Prop $e 'rollback')) { Invoke-CaRollback",
	} {
		if !strings.Contains(s, want) {
			t.Errorf("the runner does not hold: %s", want)
		}
	}
}

func TestInputsHoldTheParts(t *testing.T) {
	if len(Parts) != 5 || Parts[0] != PartDatabase {
		t.Fatal(Parts)
	}
	for _, p := range Parts {
		if !strings.Contains(script("backup")+script("restore"), p) && p != PartKey {
			t.Errorf("no script names the part %s", p)
		}
	}
	if MaxPart != 64<<20 || !strings.Contains(script("backup"), "67108864") {
		t.Error("the part limit differs from the script's")
	}
}

// ---- the seal, against Go's crypto/hpke through the keystore's package. Needs PowerShell (pwsh or powershell); CI has it on Windows and the
// builder runs it in a container. ----

// shells are the PowerShells found: PowerShell 7 and, on Windows, Windows PowerShell 5.1 (the one the agent runs the scripts in).
func shells(t *testing.T) []string {
	t.Helper()
	var out []string
	for _, n := range []string{"pwsh", "powershell"} {
		if p, err := exec.LookPath(n); err == nil {
			out = append(out, p)
		}
	}
	if len(out) == 0 {
		t.Skip("no PowerShell")
	}
	return out
}

// corePrelude lets the seal compile on PowerShell 7, where System.Numerics is System.Runtime.Numerics (Windows PowerShell 5.1, which the
// agent runs the scripts in, needs no help).
const corePrelude = `if ($PSVersionTable.PSEdition -eq 'Core') { function Add-Type($ReferencedAssemblies, $Language, $TypeDefinition) { Microsoft.PowerShell.Utility\Add-Type -ReferencedAssemblies 'System.Runtime.Numerics', 'System.Security.Cryptography', 'System.Runtime', 'System.Collections', 'netstandard' -Language CSharp -TypeDefinition $TypeDefinition } }
`

func runPS(t *testing.T, ps, text string) string {
	t.Helper()
	dir := t.TempDir()
	f := filepath.Join(dir, "t.ps1")
	if err := os.WriteFile(f, []byte(corePrelude+text), 0o600); err != nil {
		t.Fatal(err)
	}
	out, err := exec.Command(ps, "-NoProfile", "-NonInteractive", "-File", f).CombinedOutput() //nolint:gosec // a PowerShell found on the PATH, a file this test made
	if err != nil {
		t.Fatalf("%v\n%s", err, out)
	}
	return strings.TrimSpace(string(out))
}

func TestSealOpensWithTheKeystoresPackage(t *testing.T) {
	for _, ps := range shells(t) {
		sealOpens(t, ps)
	}
}

func sealOpens(t *testing.T, ps string) {
	seal, err := os.ReadFile("src/seal.txt")
	if err != nil {
		t.Fatal(err)
	}
	priv, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	org, key := uuid.New(), uuid.New()
	for _, n := range []int{1, 15, 16, 17, 32, 33, 48, 100, 200} {
		pw := strings.Repeat("Zq7", 100)[:n]
		cred := uuid.New()
		script := string(seal) + "\n" +
			"$r = New-CaSealedPassword '" + base64.StdEncoding.EncodeToString(priv.PublicKey().Bytes()) + "' '" + org.String() + "' '" + key.String() + "' '" + pw + "'\n" +
			"ConvertTo-Json -InputObject $r -Compress\n"
		var got struct {
			CredentialID uuid.UUID `json:"credentialId"`
			KeyID        uuid.UUID `json:"keyId"`
			Enc          []byte    `json:"enc"`
			CT           []byte    `json:"ct"`
		}
		if err := json.Unmarshal([]byte(runPS(t, ps, script)), &got); err != nil {
			t.Fatal(err)
		}
		_ = cred
		info := escrowcrypto.Context{Org: org.String(), Device: "credential", Volume: got.CredentialID.String(), Protector: "secret", OrgKey: key.String()}.Info()
		plain, err := escrowcrypto.OpenRaw(priv.Bytes(), info, got.Enc, got.CT)
		if err != nil {
			t.Fatalf("length %d: %v", n, err)
		}
		if string(plain) != pw || got.KeyID != key {
			t.Errorf("length %d: opened %q", n, plain)
		}
		// bound to its credential, its organization and its key
		other := escrowcrypto.Context{Org: org.String(), Device: "credential", Volume: uuid.NewString(), Protector: "secret", OrgKey: key.String()}.Info()
		if _, err := escrowcrypto.OpenRaw(priv.Bytes(), other, got.Enc, got.CT); err == nil {
			t.Error("a password sealed for one credential opened as another")
		}
	}
}

// X25519 with a chosen ephemeral key gives Go's public key and the same shared secret, which is what the seal's first step rests on.
func TestX25519MatchesGo(t *testing.T) {
	for _, ps := range shells(t) {
		x25519Matches(t, ps)
	}
}

func x25519Matches(t *testing.T, ps string) {
	seal, err := os.ReadFile("src/seal.txt")
	if err != nil {
		t.Fatal(err)
	}
	sk, _ := ecdh.X25519().GenerateKey(rand.Reader)
	peer, _ := ecdh.X25519().GenerateKey(rand.Reader)
	want, err := sk.ECDH(peer.PublicKey())
	if err != nil {
		t.Fatal(err)
	}
	script := string(seal) + "\nInitialize-CaSeal\n" +
		"$sk = [Convert]::FromBase64String('" + base64.StdEncoding.EncodeToString(sk.Bytes()) + "')\n" +
		"$peer = [Convert]::FromBase64String('" + base64.StdEncoding.EncodeToString(peer.PublicKey().Bytes()) + "')\n" +
		"$base = New-Object byte[] 32; $base[0] = 9\n" +
		"[Convert]::ToBase64String([EasyRmmHpke]::X25519($sk, $base))\n[Convert]::ToBase64String([EasyRmmHpke]::X25519($sk, $peer))\n"
	lines := strings.Split(runPS(t, ps, script), "\n")
	if len(lines) != 2 {
		t.Fatalf("output %q", lines)
	}
	if strings.TrimSpace(lines[0]) != base64.StdEncoding.EncodeToString(sk.PublicKey().Bytes()) {
		t.Error("the public key differs from Go's")
	}
	if strings.TrimSpace(lines[1]) != base64.StdEncoding.EncodeToString(want) {
		t.Error("the shared secret differs from Go's")
	}
}

// Every script and both runner texts parse in PowerShell.
func TestScriptsParse(t *testing.T) {
	for _, ps := range shells(t) {
		scriptsParse(t, ps)
	}
}

func scriptsParse(t *testing.T, ps string) {
	files, _ := filepath.Glob("scripts/*.ps1")
	more, _ := filepath.Glob("testdata/ca-restore-*.txt")
	files = append(files, more...)
	if len(files) != 7 {
		t.Fatalf("%v", files)
	}
	for _, f := range files {
		abs, _ := filepath.Abs(f)
		text := "$e = $null; $t = $null; $null = [System.Management.Automation.Language.Parser]::ParseFile('" + abs + "', [ref]$t, [ref]$e); " +
			"if ($e.Count -gt 0) { $e | ForEach-Object { $_.Message + ' at ' + $_.Extent.StartLineNumber }; exit 1 }\n"
		runPS(t, ps, text)
	}
}

// The real results of the scripts on a Windows computer (scripts/ci/test-cabackup.ps1 writes them to the folder this variable names) are
// read strictly by the types the service reads them with.
func TestRealResultsDecode(t *testing.T) {
	dir := os.Getenv("EASYRMM_CABACKUP_RESULTS")
	if dir == "" {
		t.Skip("EASYRMM_CABACKUP_RESULTS is not set")
	}
	read := func(name string, into any) {
		t.Helper()
		b, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			t.Fatal(err)
		}
		dec := json.NewDecoder(bytes.NewReader(b))
		dec.DisallowUnknownFields()
		if err := dec.Decode(into); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
	}
	var b cabackups.BackupResult
	read("backup.json", &b)
	if len(b.Parts) == 0 || b.CAThumbprint == "" || len(b.CACertHashes) == 0 || b.BackupTime.IsZero() {
		t.Errorf("backup result: %+v", b)
	}
	var v VerifyResult
	read("verify.json", &v)
	if !v.OK {
		t.Errorf("verify: %+v", v)
	}
	var s cabackups.RestoreStatus
	read("status.json", &s)
	if s.State != cabackups.RestoreSucceeded {
		t.Errorf("status: %+v", s)
	}
	var vk VerifyResult
	if _, err := os.Stat(filepath.Join(dir, "verify_key.json")); err == nil {
		read("verify_key.json", &vk)
		if !vk.OK || vk.Thumbprint == "" {
			t.Errorf("key verify: %+v", vk)
		}
	}
	if code := os.Getenv("EASYRMM_CABACKUP_EXPECT_INCLUDE_KEY"); code == "1" && (b.Password == nil || !b.IncludeKey) {
		t.Error("a key-bearing backup has no sealed password")
	}
}

// contains reports whether s has f; a name that ends in a letter must end there (Write-Host is not Write-HostRunFile).
func contains(s, f string) bool {
	last := f[len(f)-1]
	if (last >= 'a' && last <= 'z') || (last >= 'A' && last <= 'Z') {
		return regexp.MustCompile(regexp.QuoteMeta(f) + `\b`).MatchString(s)
	}
	return strings.Contains(s, f)
}
