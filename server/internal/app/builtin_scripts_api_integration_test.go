//go:build integration

package app_test

import (
	"context"
	"crypto/ed25519"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/scriptlib"
)

type builtinView struct {
	ID          string `json:"id"`
	Level       string `json:"level"`
	Name        string `json:"name"`
	Description string `json:"description"`
	Shell       string `json:"shell"`
	Body        string `json:"body"`
	Builtin     *bool  `json:"builtin"`
	Category    string `json:"category"`
	CanEdit     bool   `json:"canEdit"`
	CanRun      bool   `json:"canRun"`
	Favorite    bool   `json:"favorite"`
}

func apiLibrary() []scriptlib.Script {
	script := func(key, platform, name, shell, category, body string) scriptlib.Script {
		return scriptlib.Script{
			Entry:       scriptlib.Entry{Key: key, Name: name, Category: category, Shell: shell, TimeoutSeconds: 90},
			Platform:    platform,
			Description: "What " + name + " does.\n\nRead-only: it changes nothing on the computer.\n\nIt takes no arguments.",
			Body:        body,
		}
	}
	return []scriptlib.Script{
		script("linux.disk.space-check", scriptlib.Linux, "Disk space check", "bash", "Disk and storage", "df -h\n"),
		script("win.disk.space-check", scriptlib.Windows, "Disk space check", "powershell", "Disk and storage", "Get-Volume\n"),
		script("linux.network.ping", scriptlib.Linux, "Ping", "bash", "Network", "ping -c 3 \"$1\"\n"),
	}
}

// TestBuiltinScriptsAPI reads, filters, stars and runs built-in scripts
// through the console API, and is refused every change to one (ADR-0094).
// The harness builds the server without starting it, so the test writes a
// library of its own the way a start writes the one EasyRMM ships with.
func TestBuiltinScriptsAPI(t *testing.T) {
	h := newHarness(t, false)
	admin, secret := setUp(t, h)
	ctx := context.Background()
	const scripts = "/api/v1/scripts"

	// Before the library is written the list is what it always was.
	var list struct{ Items []builtinView }
	admin.expect(http.StatusOK, "GET", scripts, nil, &list)
	if len(list.Items) != 0 {
		t.Fatalf("scripts of a new installation the harness built: %+v", list.Items)
	}
	if got, err := h.deps.Jobs.SyncBuiltinScripts(ctx, apiLibrary()); err != nil || got.Added != 3 {
		t.Fatalf("writing the library: %+v %v", got, err)
	}

	// --- The categories ------------------------------------------------------
	var categories struct{ Items []string }
	admin.expect(http.StatusOK, "GET", "/api/v1/script-categories", nil, &categories)
	if !slices.Equal(categories.Items, scriptlib.Categories) || len(categories.Items) == 0 {
		t.Errorf("categories: %v", categories.Items)
	}
	wantStatus(t, h.client().do("GET", "/api/v1/script-categories", nil), http.StatusUnauthorized, "unauthenticated")

	// --- Reading -------------------------------------------------------------
	acme := orgID(t, admin, "Acme")
	var own, orgScript builtinView
	admin.expect(http.StatusCreated, "POST", scripts, map[string]any{"name": "Ping", "shell": "powershell", "body": "Test-Connection $args[0]", "category": "Network"}, &own)
	if own.Builtin == nil || *own.Builtin || own.Category != "Network" || !own.CanEdit {
		t.Errorf("an own script: %+v", own)
	}
	admin.expect(http.StatusCreated, "POST", scripts, map[string]any{"organizationId": acme, "name": "Uptime", "shell": "bash", "body": "uptime"}, &orgScript)
	if orgScript.Builtin == nil || *orgScript.Builtin || orgScript.Category != "" {
		t.Errorf("an own script without a category: %+v", orgScript)
	}
	names := func(c *client, query string) string {
		t.Helper()
		var l struct{ Items []builtinView }
		c.expect(http.StatusOK, "GET", scripts+query, nil, &l)
		var out []string
		for _, s := range l.Items {
			if s.Builtin == nil || s.Body != "" {
				t.Errorf("%s: %+v", query, s)
				continue
			}
			if *s.Builtin && (s.CanEdit || !s.CanRun || s.Level != "shared" || s.Category == "") {
				t.Errorf("%s: a built-in script as %+v", query, s)
			}
			out = append(out, s.Name+" ("+s.Shell+")")
		}
		return strings.Join(out, ", ")
	}
	for query, want := range map[string]string{
		"":                "Disk space check (bash), Disk space check (powershell), Ping (bash), Ping (powershell), Uptime (bash)",
		"?source=builtin": "Disk space check (bash), Disk space check (powershell), Ping (bash)",
		"?source=custom":  "Ping (powershell), Uptime (bash)",
		"?source=":        "Disk space check (bash), Disk space check (powershell), Ping (bash), Ping (powershell), Uptime (bash)",
		"?category=" + url.QueryEscape("Network"):                         "Ping (bash), Ping (powershell)",
		"?source=builtin&category=" + url.QueryEscape("Disk and storage"): "Disk space check (bash), Disk space check (powershell)",
		"?source=custom&category=" + url.QueryEscape("Network"):           "Ping (powershell)",
		"?category=" + url.QueryEscape("Server roles"):                    "",
		"?source=builtin&level=shared&q=ping":                             "Ping (bash)",
		"?source=builtin&organizationId=" + acme:                          "",
		"?source=custom&organizationId=" + acme:                           "Uptime (bash)",
	} {
		if got := names(admin, query); got != want {
			t.Errorf("GET %s%s: %s, want %s", scripts, query, got, want)
		}
	}
	wantStatus(t, admin.do("GET", scripts+"?source=vendor", nil), http.StatusUnprocessableEntity, "validation_failed")

	var linuxCheck builtinView
	admin.expect(http.StatusOK, "GET", scripts+"?source=builtin&q=disk", nil, &list)
	if len(list.Items) != 2 || list.Items[0].Shell != "bash" {
		t.Fatalf("the two disk checks: %+v", list.Items)
	}
	admin.expect(http.StatusOK, "GET", scripts+"/"+list.Items[0].ID, nil, &linuxCheck)
	if linuxCheck.Builtin == nil || !*linuxCheck.Builtin || linuxCheck.Body != "df -h\n" || linuxCheck.Category != "Disk and storage" ||
		!strings.Contains(linuxCheck.Description, "does.\n\nRead-only") || linuxCheck.CanEdit || !linuxCheck.CanRun {
		t.Errorf("a built-in script: %+v", linuxCheck)
	}

	// --- A category on an installation's own scripts -------------------------
	bad := admin.do("POST", scripts, map[string]any{"name": "x", "shell": "sh", "body": "true", "category": "Miscellaneous"})
	wantStatus(t, bad, http.StatusUnprocessableEntity, "validation_failed")
	if !strings.Contains(string(bad.body), `"category":"Choose one of the listed categories, or none."`) {
		t.Errorf("a category that is not one: %s", bad.body)
	}
	wantStatus(t, admin.do("PATCH", scripts+"/"+own.ID, map[string]any{"category": "network"}), http.StatusUnprocessableEntity, "validation_failed")
	admin.expect(http.StatusOK, "PATCH", scripts+"/"+own.ID, map[string]any{"category": "Security"}, &own)
	if own.Category != "Security" {
		t.Errorf("a changed category: %+v", own)
	}
	admin.expect(http.StatusOK, "PATCH", scripts+"/"+own.ID, map[string]any{"description": "Is it there?"}, &own)
	if own.Category != "Security" || own.Description != "Is it there?" {
		t.Errorf("a change that leaves the category alone: %+v", own)
	}
	admin.expect(http.StatusOK, "PATCH", scripts+"/"+own.ID, map[string]any{"category": ""}, &own)
	if own.Category != "" {
		t.Errorf("a cleared category: %+v", own)
	}

	// --- Nothing sets what makes a script built in ---------------------------
	for _, field := range []string{"builtin", "builtinKey", "builtin_key"} {
		for _, r := range []response{
			admin.do("POST", scripts, map[string]any{"name": "Mine", "shell": "sh", "body": "true", field: "win.mine"}),
			admin.do("PATCH", scripts+"/"+own.ID, map[string]any{field: "win.mine"}),
		} {
			wantStatus(t, r, http.StatusUnprocessableEntity, "validation_failed")
			if !strings.Contains(string(r.body), `"`+field+`":"is not a recognized field"`) {
				t.Errorf("%s in a request: %s", field, r.body)
			}
		}
	}
	if got := names(admin, "?source=builtin"); got != "Disk space check (bash), Disk space check (powershell), Ping (bash)" {
		t.Errorf("built-in scripts after the attempts: %s", got)
	}
	if got := names(admin, "?source=custom"); got != "Ping (powershell), Uptime (bash)" {
		t.Errorf("own scripts after the attempts: %s", got)
	}

	// --- Nobody changes or deletes a built-in script -------------------------
	invite(t, h, admin, "tess@acme.example", []map[string]any{{"role": "technician", "organizationId": acme}})
	tech := h.client()
	tech.signIn("tess@acme.example", "a long and unusual passphrase", "")
	for who, c := range map[string]*client{"the super administrator": admin, "a technician": tech} {
		for _, r := range []response{
			c.do("PATCH", scripts+"/"+linuxCheck.ID, map[string]any{"body": "rm -rf /"}),
			c.do("PATCH", scripts+"/"+linuxCheck.ID, map[string]any{"category": "Network"}),
			c.do("DELETE", scripts+"/"+linuxCheck.ID, nil),
		} {
			wantStatus(t, r, http.StatusConflict, "builtin_script")
			if !strings.Contains(string(r.body), "This is a built-in script. Duplicate it to make your own version.") {
				t.Errorf("%s: %s", who, r.body)
			}
		}
	}
	admin.expect(http.StatusOK, "GET", scripts+"/"+linuxCheck.ID, nil, &linuxCheck)
	if linuxCheck.Body != "df -h\n" || linuxCheck.Category != "Disk and storage" {
		t.Errorf("the built-in script after the attempts: %+v", linuxCheck)
	}
	// Duplicate is a new script with the built-in script's text: an own one.
	var copied builtinView
	admin.expect(http.StatusCreated, "POST", scripts, map[string]any{
		"name": "Copy of " + linuxCheck.Name, "description": linuxCheck.Description, "shell": linuxCheck.Shell, "body": linuxCheck.Body,
		"timeoutSeconds": 90, "category": linuxCheck.Category,
	}, &copied)
	if copied.Builtin == nil || *copied.Builtin || !copied.CanEdit || copied.Category != "Disk and storage" || copied.Description != linuxCheck.Description {
		t.Errorf("the copy: %+v", copied)
	}
	admin.expect(http.StatusNoContent, "DELETE", scripts+"/"+copied.ID, nil, nil)

	// --- Starred, offered for a device it fits, and run ----------------------
	var hq idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "HQ", "timezone": "UTC"}, &hq)
	var token struct {
		Secret string `json:"secret"`
	}
	admin.expect(http.StatusCreated, "POST", "/api/v1/sites/"+hq.ID+"/enrollment-tokens", map[string]any{"name": "Library", "expiresInDays": 1}, &token)
	ac := h.agentClient()
	key := newKey(t)
	enr, err := ac.Enroll(ctx, token.Secret, key.Public().(ed25519.PublicKey), facts("lib-01"))
	if err != nil {
		t.Fatal(err)
	}
	jobKey, err := agentproto.DecodeKey(enr.JobKey)
	if err != nil {
		t.Fatal(err)
	}
	ac.SetIdentity(enr.DeviceID, key)
	if _, err := ac.Heartbeat(ctx, agentproto.HeartbeatRequest{Facts: facts("lib-01")}); err != nil {
		t.Fatal(err)
	}

	var starred builtinView
	tech.expect(http.StatusOK, "PUT", scripts+"/"+linuxCheck.ID+"/favorite", nil, &starred)
	if !starred.Favorite || starred.Builtin == nil || !*starred.Builtin {
		t.Errorf("a starred built-in script: %+v", starred)
	}
	// The tree's Run script menu asks for the favorites; the Linux device's
	// own list has the built-in scripts for Linux only.
	if got := names(tech, "?favorite=true"); got != "Disk space check (bash)" {
		t.Errorf("the technician's favorites: %s", got)
	}
	if got := names(admin, "?favorite=true"); got != "" {
		t.Errorf("another person's favorites: %s", got)
	}
	if got := names(tech, "?deviceId="+enr.DeviceID); got != "Disk space check (bash), Ping (bash), Uptime (bash)" {
		t.Errorf("scripts for the Linux device: %s", got)
	}
	var job struct {
		ID         string `json:"id"`
		ScriptID   string `json:"scriptId"`
		ScriptName string `json:"scriptName"`
		Total      int    `json:"total"`
	}
	tech.expect(http.StatusCreated, "POST", "/api/v1/jobs", map[string]any{"scriptId": linuxCheck.ID, "deviceIds": []string{enr.DeviceID}, "args": []string{}, "timeoutSeconds": 90, "waitHours": 24}, &job)
	if job.ScriptID != linuxCheck.ID || job.ScriptName != "Disk space check" || job.Total != 1 {
		t.Errorf("the job: %+v", job)
	}
	poll, err := ac.Poll(ctx, nil, nil)
	if err != nil || len(poll.Jobs) != 1 {
		t.Fatalf("poll %+v %v", poll, err)
	}
	p, err := agentproto.VerifyJob(jobKey, poll.Jobs[0], enr.DeviceID, time.Now())
	if err != nil || p.Script != "df -h\n" || p.Shell != "bash" || p.TimeoutSeconds != 90 {
		t.Errorf("what the agent was sent: %+v %v", p, err)
	}

	// --- A scheduled task follows its built-in script through an upgrade -----
	type taskView struct {
		ID            string `json:"id"`
		ScriptName    string `json:"scriptName"`
		ScriptSHA256  string `json:"scriptSha256"`
		ScriptChanged bool   `json:"scriptChanged"`
		ScriptMissing bool   `json:"scriptMissing"`
	}
	var task taskView
	// Saving a task takes a second factor confirmed in the last minutes (ADR-0055).
	admin.expect(http.StatusOK, "POST", "/api/v1/auth/step-up/totp", map[string]string{"code": code(t, secret, time.Now().Add(30*time.Second))}, nil)
	admin.expect(http.StatusCreated, "POST", "/api/v1/scheduled-tasks", map[string]any{
		"name": "Disk check, nightly", "organizationId": acme, "scriptId": linuxCheck.ID, "scriptArgs": []string{}, "deviceIds": []string{},
		"schedule": map[string]any{"kind": "daily", "at": "03:00"}, "missedRunRule": "skip", "waitHours": 24,
	}, &task)
	if task.ScriptName != "Disk space check" || len(task.ScriptSHA256) != 64 || task.ScriptChanged || task.ScriptMissing {
		t.Fatalf("a task on a built-in script: %+v", task)
	}
	pinned := task.ScriptSHA256
	changed := apiLibrary()
	changed[0].Body = "df -hT\n"
	if got, err := h.deps.Jobs.SyncBuiltinScripts(ctx, changed); err != nil || got.Updated != 1 || got.Repinned != 1 || got.Orphaned != 0 {
		t.Fatalf("an upgrade that changes the script's text: %+v %v", got, err)
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/scheduled-tasks/"+task.ID, nil, &task)
	if task.ScriptSHA256 == pinned || task.ScriptChanged || task.ScriptMissing {
		t.Errorf("the task after the upgrade: pinned %s before, %+v now", pinned, task)
	}

	// --- An upgrade that retires the script ----------------------------------
	if got, err := h.deps.Jobs.SyncBuiltinScripts(ctx, apiLibrary()[1:]); err != nil || got.Removed != 1 || got.Added+got.Updated != 0 || got.Orphaned != 1 {
		t.Fatalf("an upgrade without the script: %+v %v", got, err)
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/scheduled-tasks/"+task.ID, nil, &task)
	if !task.ScriptMissing || task.ScriptChanged || task.ScriptName != "" {
		t.Errorf("the task whose script was retired: %+v", task)
	}
	wantStatus(t, tech.do("GET", scripts+"/"+linuxCheck.ID, nil), http.StatusNotFound, "not_found")
	if got := names(tech, "?favorite=true"); got != "" {
		t.Errorf("favorites after the script was retired: %s", got)
	}
	var kept struct {
		ScriptID   *string `json:"scriptId"`
		ScriptName string  `json:"scriptName"`
		Body       string  `json:"body"`
	}
	tech.expect(http.StatusOK, "GET", "/api/v1/jobs/"+job.ID, nil, &kept)
	if kept.ScriptID != nil || kept.ScriptName != "Disk space check" || kept.Body != "df -h\n" {
		t.Errorf("the job that ran the retired script: %+v", kept)
	}
}
