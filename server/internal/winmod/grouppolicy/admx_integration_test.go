//go:build integration

package grouppolicy_test

import (
	"archive/zip"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"unicode/utf16"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/admx"
	. "github.com/paulmataruso/easyrmm/server/internal/winmod/grouppolicy" //nolint:revive // the tests read as the package's own
)

func sample(t *testing.T, name string) string {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("testdata", "sample", name))
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(string(b)), "\n")
	return strings.TrimSpace(lines[len(lines)-1]) + "\n"
}

func utf16le(s string) []byte {
	var b []byte
	for _, u := range utf16.Encode([]rune(s)) {
		b = binary.LittleEndian.AppendUint16(b, u)
	}
	return binary.LittleEndian.AppendUint16(b, 0)
}

type fetchedFile struct {
	Path   string `json:"path"`
	Size   int    `json:"size"`
	SHA256 string `json:"sha256"`
}

// manifestOutput is a listing page for the files of a recorded fetch.
func manifestOutput(t *testing.T, recordedFetches []string, extra ...fetchedFile) string {
	t.Helper()
	var files []fetchedFile
	for _, name := range recordedFetches {
		var env struct {
			Data struct {
				Files []fetchedFile `json:"files"`
			} `json:"data"`
		}
		if err := json.Unmarshal([]byte(strings.TrimPrefix(sample(t, name), "EASYRMM-WINMOD-RESULT-V1 ")), &env); err != nil {
			t.Fatal(err)
		}
		files = append(files, env.Data.Files...)
	}
	files = append(files, extra...)
	data, _ := json.Marshal(map[string]any{"source": "controller", "lang": "en-US", "langFound": true, "languages": []string{"en-US"}, "total": len(files), "offset": 0, "next": nil, "files": files})
	return `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":` + string(data) + `,"error":null}` + "\n"
}

func polGz(t *testing.T, entries []admx.PolEntry) string {
	t.Helper()
	var buf bytes.Buffer
	w := gzip.NewWriter(&buf)
	_, _ = w.Write(admx.BuildPol(entries))
	_ = w.Close()
	return base64.StdEncoding.EncodeToString(buf.Bytes())
}

// The whole transfer, with the real scripts' recorded outputs: list, fetch (one file in two parts), build the catalogue, show a setting's
// state from a GPO's registry policy, plan a change, compare with a backup.
func TestTemplateTransferCatalogueAndState(t *testing.T) {
	f := newFx(t)
	st, err := f.svc.AdmxStatus(f.ctx, f.tech, f.dev)
	if err != nil || st.Listed != 0 || st.Ready || st.Next != nil {
		t.Fatalf("before any listing: %v %+v", err, st)
	}
	if _, err := f.svc.AdmxStatus(f.ctx, f.ro, f.dev); err == nil {
		t.Error("Read-Only read the template state")
	}
	if _, err := f.svc.AdmxStatus(f.ctx, f.admin, f.otherDev); err == nil {
		t.Error("another organization's controller")
	}

	// The real first page of the listing: 150 of 448 files, so the listing is not complete.
	run, err := f.run(f.admin, f.dev, "admx_manifest", `{"lang":"en-US","offset":0,"pageSize":150}`, "")
	if err != nil {
		t.Fatal(err)
	}
	f.finish(f.dev, run, sample(t, "admx_manifest_page0.txt"))
	st, _ = f.svc.AdmxStatus(f.ctx, f.tech, f.dev)
	if st.Listed != 150 || st.Total != 448 || st.ListNext == nil || *st.ListNext != 150 || st.Ready || st.Next != nil || !st.LangFound || st.Source != "controller" {
		t.Fatalf("after the first page: %+v", st)
	}
	if _, _, err := f.svc.Catalogue(f.ctx, f.tech, f.dev); code(err) != "templates_not_loaded" {
		t.Errorf("a catalogue before the files are here: %v", err)
	}

	// A new listing (offset 0 again) of the files the recorded fetches carry, plus the big one that needs two parts.
	big := fetchedFile{Path: "inetres.admx", Size: 1718751, SHA256: ""}
	var env struct {
		Data struct {
			Files []fetchedFile `json:"files"`
		} `json:"data"`
	}
	_ = json.Unmarshal([]byte(strings.TrimPrefix(sample(t, "admx_fetch_inetres_1.txt"), "EASYRMM-WINMOD-RESULT-V1 ")), &env)
	big.SHA256 = env.Data.Files[0].SHA256
	run, _ = f.run(f.admin, f.dev, "admx_manifest", `{"lang":"en-US","offset":0,"pageSize":150}`, "")
	f.finish(f.dev, run, manifestOutput(t, []string{"admx_fetch_six.txt"}, big))
	st, _ = f.svc.AdmxStatus(f.ctx, f.tech, f.dev)
	if st.Listed != 7 || st.Total != 7 || st.ListNext != nil || st.Next == nil || st.Stored != 0 || len(strings.Split(st.Next.Paths, "|")) != 7 || st.Next.Offset != 0 {
		t.Fatalf("after the second listing: %+v", st)
	}

	// A hash that does not match the content stores nothing.
	tampered := sample(t, "admx_fetch_six.txt")
	at := strings.Index(tampered, `"sha256":"`) + len(`"sha256":"`)
	flip := "0"
	if tampered[at] == '0' {
		flip = "1"
	}
	tampered = tampered[:at] + flip + tampered[at+1:]
	run, _ = f.run(f.admin, f.dev, "admx_fetch", `{"paths":"AutoPlay.admx|W32Time.admx","offset":0}`, "")
	f.finish(f.dev, run, tampered)
	if n := f.count(`SELECT count(*) FROM gpo_admx_files`); n != 5 {
		t.Fatalf("the file whose hash does not match was kept, or another was not: %d files", n)
	}
	f.exec(`DELETE FROM gpo_admx_files`)

	// The six recorded files, in one fetch.
	run, _ = f.run(f.admin, f.dev, "admx_fetch", `{"paths":"`+st.Next.Paths[:strings.Index(st.Next.Paths, "|")]+`","offset":0}`, "")
	f.finish(f.dev, run, sample(t, "admx_fetch_six.txt"))
	st, _ = f.svc.AdmxStatus(f.ctx, f.tech, f.dev)
	if st.Stored != 6 || st.Ready || st.Next == nil || st.Next.Paths != "inetres.admx" || st.Next.Offset != 0 {
		t.Fatalf("after the six files: %+v", st)
	}

	// A second part with no first part held is ignored.
	run, _ = f.run(f.admin, f.dev, "admx_fetch", `{"paths":"inetres.admx|AutoPlay.admx","offset":`+itoa(FetchBudget)+`}`, "")
	f.finish(f.dev, run, sample(t, "admx_fetch_inetres_2.txt"))
	if n := f.count(`SELECT count(*) FROM gpo_admx_partial`); n != 0 {
		t.Fatalf("a part out of order was held: %d", n)
	}
	// One file in two parts: the first part is held, the next call asks for the rest, and only the whole is stored.
	run, _ = f.run(f.admin, f.dev, "admx_fetch", `{"paths":"inetres.admx|AutoPlay.admx","offset":0}`, "")
	f.finish(f.dev, run, sample(t, "admx_fetch_inetres_1.txt"))
	st, _ = f.svc.AdmxStatus(f.ctx, f.tech, f.dev)
	if st.Stored != 6 || st.Next == nil || st.Next.Paths != "inetres.admx" || st.Next.Offset != FetchBudget {
		t.Fatalf("after the first part: %+v", st)
	}
	run, _ = f.run(f.admin, f.dev, "admx_fetch", `{"paths":"inetres.admx|AutoPlay.admx","offset":`+itoa(FetchBudget)+`}`, "")
	f.finish(f.dev, run, sample(t, "admx_fetch_inetres_2.txt"))
	st, _ = f.svc.AdmxStatus(f.ctx, f.tech, f.dev)
	if !st.Ready || st.Stored != 7 || st.Hash == "" || st.Next != nil {
		t.Fatalf("after the second part: %+v", st)
	}
	if n := f.count(`SELECT count(*) FROM gpo_admx_partial`); n != 0 {
		t.Errorf("a finished file left a partial: %d", n)
	}

	cat, _, err := f.svc.Catalogue(f.ctx, f.tech, f.dev)
	if err != nil {
		t.Fatal(err)
	}
	p, ok := cat.Policy("Microsoft.Policies.WindowsTimeService:W32TIME_POLICY_ENABLE_NTPCLIENT")
	if !ok || p.Display != "Enable Windows NTP Client" || len(cat.Policies) < 100 {
		t.Fatalf("catalogue: %v %d", ok, len(cat.Policies))
	}
	again, _, _ := f.svc.Catalogue(f.ctx, f.tech, f.dev)
	if again != cat {
		t.Error("the catalogue was rebuilt though the files did not change")
	}
	tree, err := f.svc.AdmxTree(f.ctx, f.tech, f.dev)
	if err != nil || len(tree) < 3 {
		t.Fatalf("tree: %v %d", err, len(tree))
	}

	// Search by setting name.
	hits, err := f.svc.AdmxPolicies(f.ctx, f.tech, f.dev, "ntp client", "", "Machine", "", "computer", false, 0, 10)
	if err != nil || hits.Total == 0 || !strings.Contains(hits.Items[0].Display, "NTP Client") {
		t.Fatalf("search: %v %+v", err, hits)
	}
	if _, err := f.svc.AdmxPolicies(f.ctx, f.tech, f.dev, "", "", "", gpoID, "computer", true, 0, 10); code(err) != "not_read" {
		t.Errorf("configured-only before the GPO's policy was read: %v", err)
	}

	// The GPO's registry policy, as pol_read would report it (the pol is made by the tests' own writer).
	f.known(f.dev, gpoID)
	pol := []admx.PolEntry{
		{Key: `Software\Policies\Microsoft\W32time\TimeProviders\NtpClient`, Value: "Enabled", Type: admx.RegDWord, Data: []byte{1, 0, 0, 0}},
		{Key: `Software\Policies\Microsoft\W32time\Parameters`, Value: "NtpServer", Type: admx.RegSZ, Data: utf16le("time.example.org,0x9")},
		{Key: `Software\Contoso\Thing`, Value: "Mystery", Type: admx.RegDWord, Data: []byte{7, 0, 0, 0}},
	}
	run, err = f.run(f.tech, f.dev, "pol_read", `{"id":"`+gpoID+`"}`, "")
	if err != nil {
		t.Fatal(err)
	}
	polOutput := func(entries []admx.PolEntry) string {
		return `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"gpoId":"` + gpoID + `","versions":{"computer":{"directory":3,"sysvol":3},"user":{"directory":0,"sysvol":0}},` +
			`"computer":{"present":true,"size":300,"sha256":"` + strings.Repeat("a", 64) + `","tooLarge":false,"gz":"` + polGz(t, entries) + `"},"user":{"present":false,"size":0,"sha256":"","tooLarge":false,"gz":""}},"error":null}` + "\n"
	}
	f.finish(f.dev, run, polOutput(pol))
	d, err := f.svc.AdmxPolicy(f.ctx, f.tech, f.dev, "Microsoft.Policies.WindowsTimeService:W32TIME_POLICY_ENABLE_NTPCLIENT", gpoID)
	if err != nil || d.Computer == nil || d.Computer.State != "enabled" || d.User != nil {
		t.Fatalf("policy: %v %+v", err, d)
	}
	d, _ = f.svc.AdmxPolicy(f.ctx, f.tech, f.dev, "Microsoft.Policies.WindowsTimeService:W32TIME_POLICY_CONFIGURE_NTPCLIENT", gpoID)
	if d.Computer.Values["W32TIME_NtpServer"] != "time.example.org,0x9" {
		t.Errorf("an element's value: %+v", d.Computer)
	}
	conf, err := f.svc.AdmxPolicies(f.ctx, f.tech, f.dev, "", "", "", gpoID, "computer", true, 0, 50)
	if err != nil || conf.Total != 2 {
		t.Fatalf("configured: %v %+v", err, conf)
	}
	extra, err := f.svc.AdmxExtra(f.ctx, f.tech, f.dev, gpoID, "computer")
	if err != nil || len(extra) != 1 || extra[0].ValueName != "Mystery" || extra[0].Value != "7" {
		t.Fatalf("extra: %v %+v", err, extra)
	}

	// Plan, then the change itself goes through the gates.
	plan, err := f.svc.PlanChange(f.ctx, f.tech, f.dev, PlanRequest{PolicyID: p.ID, Scope: "computer", Choice: admx.Choice{State: "disabled"}})
	if err != nil || len(plan.Ops) != 1 || plan.Ops[0].Op != "set" || plan.Ops[0].Value != "0" || plan.Setting != "Enable Windows NTP Client" {
		t.Fatalf("plan: %v %+v", err, plan)
	}
	if _, err := f.svc.PlanChange(f.ctx, f.tech, f.dev, PlanRequest{PolicyID: p.ID, Scope: "user", Choice: admx.Choice{State: "enabled"}}); err == nil {
		t.Error("a computer setting planned for users")
	}
	if _, err := f.svc.PlanChange(f.ctx, f.tech, f.dev, PlanRequest{PolicyID: "nope:nope", Scope: "computer", Choice: admx.Choice{State: "enabled"}}); err == nil {
		t.Error("an unknown setting planned")
	}
	apply := `{"id":"` + gpoID + `","scope":"computer","ops":` + jsonString(plan.OpsText) + `,"setting":"Enable Windows NTP Client",` + why + `}`
	if _, err := f.run(f.tech, f.dev, "policy_apply", apply, ""); err == nil {
		t.Error("a Technician changed a setting")
	}
	run, err = f.run(f.admin, f.dev, "policy_apply", apply, "")
	if err != nil {
		t.Fatal(err)
	}
	zipRaw := zipBytes(2500)
	sum := hexSum(zipRaw)
	bid := uuid.NewString()
	f.finish(f.dev, run, `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"summary":"Changed the policy setting Enable Windows NTP Client in A.",`+
		`"before":{"HKLM\\Software\\Policies\\Microsoft\\W32time\\TimeProviders\\NtpClient\\Enabled":"DWord: 1"},"after":{"HKLM\\Software\\Policies\\Microsoft\\W32time\\TimeProviders\\NtpClient\\Enabled":"DWord: 0"},`+
		`"gpoId":"`+gpoID+`","gpoName":"A","backup":{"backupId":"`+bid+`","domain":"corp.example","gpoId":"`+gpoID+`","gpoName":"A","size":2500,"sha256":"`+sum+`",`+
		`"computer":{"directory":3,"sysvol":3},"user":{"directory":0,"sysvol":0},"zip":"`+base64.StdEncoding.EncodeToString(zipRaw)+`"},`+
		`"versionBefore":{"computer":{"directory":3,"sysvol":3},"user":{"directory":0,"sysvol":0}},"versionAfter":{"computer":{"directory":4,"sysvol":4},"user":{"directory":0,"sysvol":0}}},"error":null}`+"\n")
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'winmod.group_policy.policy_apply.change' AND details->>'diff' LIKE '%DWord: 0%' AND details->>'diff' LIKE '%DWord: 1%'`); n != 1 {
		t.Errorf("the change's audit row: %d", n)
	}
	// A Default policy needs its name, then two people.
	dp := `{"id":"` + DefaultDomainPolicyID + `","scope":"computer","ops":` + jsonString(plan.OpsText) + `,"setting":"S",` + why + `,"confirmName":"Default Domain Policy"}`
	if _, err := f.run(f.admin, f.dev, "policy_apply", dp, ""); code(err) != "approval_required" {
		t.Errorf("a template change of the Default Domain Policy: %v", err)
	}

	// The settings diff: a stored backup (before the change) against the GPO as last read.
	var zb bytes.Buffer
	zw := zip.NewWriter(&zb)
	w, _ := zw.Create("{" + bid + "}/DomainSysvol/GPO/Machine/registry.pol")
	_, _ = w.Write(admx.BuildPol([]admx.PolEntry{
		{Key: `Software\Policies\Microsoft\W32time\TimeProviders\NtpClient`, Value: "Enabled", Type: admx.RegDWord, Data: []byte{1, 0, 0, 0}},
		{Key: `Software\Policies\Microsoft\W32time\Parameters`, Value: "NtpServer", Type: admx.RegSZ, Data: utf16le("old.example.org")},
	}))
	_ = zw.Close()
	// A change drops the stored read of its GPO, so the console reads it again after one.
	if d, err := f.svc.AdmxPolicy(f.ctx, f.tech, f.dev, p.ID, gpoID); err != nil || d.Computer != nil {
		t.Fatalf("the read of a changed GPO was kept: %v %+v", err, d)
	}
	if _, err := f.svc.Diff(f.ctx, f.admin, f.dev, gpoID, nil, nil); err == nil {
		t.Error("a diff with no backup named")
	}
	run, _ = f.run(f.tech, f.dev, "pol_read", `{"id":"`+gpoID+`"}`, "")
	pol[0].Data = []byte{0, 0, 0, 0}
	f.finish(f.dev, run, polOutput(pol))
	var backupID uuid.UUID
	f.exec(`DELETE FROM gpo_backups WHERE backup_id = $1`, bid)
	bid2 := uuid.NewString()
	backupID = f.id(`INSERT INTO gpo_backups (organization_id, site_id, device_id, domain, gpo_id, gpo_name, backup_id, kind, action, size_bytes, sha256, zip)
		VALUES ($1, $2, $3, 'corp.example', $4, 'A', $5, 'automatic', 'group_policy.policy_apply', $6, $7, $8) RETURNING id`, f.org, f.site, f.dev, gpoID, bid2, zb.Len(), hexSum(zb.Bytes()), zb.Bytes())
	diff, err := f.svc.Diff(f.ctx, f.admin, f.dev, gpoID, &backupID, nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(diff.Computer) != 3 || len(diff.User) != 0 {
		t.Fatalf("diff: %+v", diff)
	}
	kinds := map[string]string{}
	for _, c := range diff.Computer {
		kinds[c.ValueName] = c.Kind + ":" + c.Setting
	}
	if kinds["Enabled"] != "changed:Enable Windows NTP Client" || !strings.HasPrefix(kinds["Mystery"], "added") || !strings.HasPrefix(kinds["NtpServer"], "changed") {
		t.Errorf("diff kinds: %v", kinds)
	}
	if _, err := f.svc.Diff(f.ctx, f.tech, f.dev, gpoID, &backupID, nil); err == nil {
		t.Error("a Technician read a backup through the diff")
	}
	if _, err := f.svc.Diff(f.ctx, f.admin, f.dev, "8f2c1b3a-5d4e-4a7b-9c1d-000000000000", &backupID, nil); err == nil {
		t.Error("a backup compared with another GPO")
	}

	// A file that vanished from the controller leaves the listing.
	run, _ = f.run(f.admin, f.dev, "admx_fetch", `{"paths":"AutoPlay.admx","offset":0}`, "")
	f.finish(f.dev, run, `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"source":"controller","done":1,"files":[{"path":"AutoPlay.admx","missing":true,"sha256":"","size":0,"total":0,"offset":0,"part":""}]},"error":null}`+"\n")
	if n := f.count(`SELECT count(*) FROM gpo_admx_manifest WHERE path = 'AutoPlay.admx'`); n != 0 {
		t.Errorf("a missing file stayed in the listing: %d", n)
	}
}

func jsonString(s string) string { b, _ := json.Marshal(s); return string(b) }

func hexSum(b []byte) string {
	h := sha256.Sum256(b)
	return hex.EncodeToString(h[:])
}
