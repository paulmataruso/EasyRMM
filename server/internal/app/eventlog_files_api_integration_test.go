//go:build integration

package app_test

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/eventrules"
)

// TestEventlogFilesAPI: the event viewer's presets, saved searches, files and
// exports through the console's endpoints, with a real agent client posting the
// chunks of a file in signed requests (the signature covers the query that names
// the file) and a server that checks the file in the background (ADR-0068,
// slices 2 and 5).
func TestEventlogFilesAPI(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	ctx := context.Background()
	acme := orgID(t, admin, "Acme")
	var hq idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "HQ", "timezone": "UTC"}, &hq)
	accepts := []string{agentproto.CapJobPwsh, agentproto.CapJobParams, agentproto.CapJobStructured, agentproto.CapJobFiles,
		agentproto.CapBuiltin("eventlog", 1), agentproto.CapBuiltin("eventlog", 2)}
	pc := windowsAt(t, h, admin, hq.ID, "win-01", accepts)
	signIn := func(email string, assignments ...map[string]any) *client {
		invite(t, h, admin, email, assignments)
		c := h.client()
		c.signIn(email, "a long and unusual passphrase", "")
		return c
	}
	tech := signIn("tess@acme.example", map[string]any{"role": "technician", "organizationId": acme, "siteId": hq.ID})
	other := signIn("tom@acme.example", map[string]any{"role": "technician", "organizationId": acme, "siteId": hq.ID})
	nobody := signIn("rory@acme.example", map[string]any{"role": "read_only", "organizationId": acme})

	// Presets are the same for everyone who is signed in.
	var presets struct {
		Items []eventrules.Preset `json:"items"`
	}
	tech.expect(http.StatusOK, "GET", "/api/v1/eventlog/presets", nil, &presets)
	if len(presets.Items) != 11 || presets.Items[0].Key != "unexpected-shutdowns" {
		t.Errorf("presets: %+v", presets.Items)
	}
	wantStatus(t, h.client().do("GET", "/api/v1/eventlog/presets", nil), http.StatusUnauthorized, "")

	// Saved searches: a person's own, without the text.
	var saved struct {
		ID string `json:"id"`
	}
	filter := map[string]any{"channels": []string{"System"}, "levels": []int{2}, "time": map[string]string{"last": "24h"}}
	tech.expect(http.StatusCreated, "POST", "/api/v1/eventlog/saved-searches", map[string]any{"name": "Errors", "filter": filter, "hasText": true}, &saved)
	wantStatus(t, tech.do("POST", "/api/v1/eventlog/saved-searches", map[string]any{"name": "errors", "filter": filter}), http.StatusConflict, "name_taken")
	wantStatus(t, tech.do("POST", "/api/v1/eventlog/saved-searches", map[string]any{"name": "x", "filter": map[string]any{"channels": []string{}}}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, nobody.do("GET", "/api/v1/eventlog/saved-searches", nil), http.StatusForbidden, "forbidden")
	var list struct {
		Items []struct {
			Name    string `json:"name"`
			HasText bool   `json:"hasText"`
		} `json:"items"`
	}
	tech.expect(http.StatusOK, "GET", "/api/v1/eventlog/saved-searches", nil, &list)
	if len(list.Items) != 1 || list.Items[0].Name != "Errors" || !list.Items[0].HasText {
		t.Errorf("the list: %+v", list.Items)
	}
	other.expect(http.StatusOK, "GET", "/api/v1/eventlog/saved-searches", nil, &list)
	if len(list.Items) != 0 {
		t.Errorf("another person sees %d", len(list.Items))
	}
	wantStatus(t, other.do("DELETE", "/api/v1/eventlog/saved-searches/"+saved.ID, nil), http.StatusNotFound, "not_found")
	if r := tech.do("DELETE", "/api/v1/eventlog/saved-searches/"+saved.ID, nil); r.status != http.StatusNoContent {
		t.Errorf("delete: %d %s", r.status, r.body)
	}

	// A file of JSON lines: made on the computer, posted in chunks, checked in the background.
	var run struct {
		RunID string `json:"runId"`
	}
	tech.expect(http.StatusAccepted, "POST", "/api/v1/devices/"+pc.id+"/eventlog",
		map[string]any{"op": "file", "format": "jsonl", "channels": []string{"System"}, "time": map[string]string{"last": "7d"}}, &run)
	poll, err := pc.ac.Poll(ctx, accepts, nil)
	if err != nil || len(poll.Jobs) != 1 {
		t.Fatalf("poll %+v %v", poll, err)
	}
	p, err := agentproto.VerifyJob(pc.key, poll.Jobs[0], pc.id, time.Now())
	if err != nil || p.Lane != "" || p.TimeoutSeconds != eventrules.FileSeconds+60 {
		t.Fatalf("%+v %v", p, err)
	}
	if st, err := pc.ac.Start(ctx, p.RunID); err != nil || !st.Proceed {
		t.Fatalf("start %+v %v", st, err)
	}
	xml := `<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><Provider Name="Service Control Manager"/><EventID>7034</EventID><Version>0</Version><Level>2</Level><Task>0</Task><Opcode>0</Opcode><Keywords>0x8080000000000000</Keywords><TimeCreated SystemTime="` +
		time.Now().UTC().Add(-time.Hour).Format("2006-01-02T15:04:05.000Z") + `"/><EventRecordID>77</EventRecordID><Execution ProcessID="1" ThreadID="2"/><Channel>System</Channel><Computer>win-01</Computer><Security/></System><EventData><Data Name="param1">=cmd</Data></EventData></Event>`
	pe, _ := eventrules.ParseXML(xml)
	ev := eventrules.Event{T: "event", Log: "System", Channel: "System", Record: 77, Provider: pe.Provider, ID: 7034, Level: 2, Keywords: "0x8080000000000000",
		Time: pe.Time, Computer: "win-01", PID: 1, TID: 2, Data: pe.Data, Message: "=A service stopped.", XML: xml}
	var raw bytes.Buffer
	zw := gzip.NewWriter(&raw)
	b, _ := json.Marshal(ev)
	_, _ = zw.Write(append(b, '\n'))
	_ = zw.Close()
	data := raw.Bytes()
	sum := sha256.Sum256(data)
	hexSum := hex.EncodeToString(sum[:])
	name := "EasyRMM-events-System-20261203T100000Z.jsonl.gz"
	if err := pc.ac.UploadFileChunk(ctx, p.RunID, name, 0, 1, int64(len(data)), hexSum, data); err != nil {
		t.Fatalf("the chunk: %v", err)
	}
	// A chunk of a file the run may not hand back is refused, and the agent is told so.
	if err := pc.ac.UploadFileChunk(ctx, p.RunID, "other.zip", 0, 1, int64(len(data)), hexSum, data); err == nil {
		t.Error("a second file was kept")
	}
	zero := 0
	res := lines(
		eventrules.Begin{T: "begin", V: 1, Op: "file", Rules: 1, AgentVersion: "9.9.9", Arch: "x64", Clock: time.Now().UTC().Format(time.RFC3339Nano)},
		eventrules.FileLine{T: "file", Kind: "jsonl", Name: name, Size: int64(len(data)), SHA256: hexSum, Count: 1},
		eventrules.End{T: "end", Complete: true, StoppedBy: "end"},
	)
	if err := pc.ac.Result(ctx, p.RunID, agentproto.ResultRequest{Status: agentproto.RunSucceeded, ExitCode: &zero, Result: res, AgentVersion: "9.9.9"}); err != nil {
		t.Fatal(err)
	}

	type fileView struct {
		ID     string `json:"id"`
		Status string `json:"status"`
		Events int64  `json:"events"`
		Kind   string `json:"kind"`
	}
	var view struct {
		State string     `json:"state"`
		Files []fileView `json:"files"`
	}
	// The server's loop checks it (the harness does not run the loops): until it has, the file is not offered.
	tech.expect(http.StatusOK, "GET", "/api/v1/job-runs/"+run.RunID+"/eventlog", nil, &view)
	if len(view.Files) != 1 || view.Files[0].Status != "checking" {
		t.Fatalf("before the check: %+v", view)
	}
	wantStatus(t, tech.do("GET", "/api/v1/eventlog-files/"+view.Files[0].ID+"/download", nil), http.StatusConflict, "file_not_ready")
	if err := h.deps.Jobs.CheckFiles(ctx); err != nil {
		t.Fatal(err)
	}
	tech.expect(http.StatusOK, "GET", "/api/v1/job-runs/"+run.RunID+"/eventlog", nil, &view)
	if len(view.Files) != 1 || view.Files[0].Status != "ready" {
		t.Fatalf("after the check: %+v", view)
	}
	file := view.Files[0]
	if file.Events != 1 || file.Kind != "jsonl" {
		t.Errorf("the file: %+v", file)
	}

	// Only the asker downloads it; CSV is made as it is read; a cell that begins with = is neutralized.
	wantStatus(t, other.do("GET", "/api/v1/eventlog-files/"+file.ID+"/download?format=csv", nil), http.StatusForbidden, "forbidden")
	wantStatus(t, h.client().do("GET", "/api/v1/eventlog-files/"+file.ID+"/download", nil), http.StatusUnauthorized, "")
	wantStatus(t, tech.do("GET", "/api/v1/eventlog-files/"+file.ID+"/download?format=xml", nil), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, tech.do("GET", "/api/v1/eventlog-files/00000000-0000-0000-0000-000000000000/download", nil), http.StatusNotFound, "not_found")
	r := tech.expect(http.StatusOK, "GET", "/api/v1/eventlog-files/"+file.ID+"/download?format=csv", nil, nil)
	if !strings.HasPrefix(string(r.body), "Time (UTC),Computer") || !strings.Contains(string(r.body), "'=A service stopped.") ||
		!strings.Contains(r.header.Get("Content-Disposition"), "attachment") || r.header.Get("X-Content-Type-Options") != "nosniff" || r.header.Get("Cache-Control") != "no-store" {
		t.Errorf("csv %q %v", r.body, r.header)
	}
	r = tech.expect(http.StatusOK, "GET", "/api/v1/eventlog-files/"+file.ID+"/download", nil, nil)
	if r.header.Get("Content-Type") != "application/gzip" || r.header.Get("Content-Length") == "" {
		t.Errorf("the checked file: %v", r.header)
	}

	// The audit log holds the record of each download, no event.
	var audit struct {
		Items []struct {
			Action  string         `json:"action"`
			Details map[string]any `json:"details"`
		} `json:"items"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/audit?action=eventlog.export&limit=100", nil, &audit)
	if len(audit.Items) != 3 { // the file operation, and two downloads
		t.Errorf("%d export records", len(audit.Items))
	}

	// Exporting a result needs a result.
	var q struct {
		RunID string `json:"runId"`
	}
	tech.expect(http.StatusAccepted, "POST", "/api/v1/devices/"+pc.id+"/eventlog", map[string]any{"op": "query", "channels": []string{"System"}}, &q)
	wantStatus(t, tech.do("GET", "/api/v1/job-runs/"+q.RunID+"/eventlog/export?format=csv", nil), http.StatusConflict, "run_open")
	poll, err = pc.ac.Poll(ctx, accepts, nil)
	if err != nil || len(poll.Jobs) != 1 {
		t.Fatalf("poll %+v %v", poll, err)
	}
	qp, _ := agentproto.VerifyJob(pc.key, poll.Jobs[0], pc.id, time.Now())
	if _, err := pc.ac.Start(ctx, qp.RunID); err != nil {
		t.Fatal(err)
	}
	qres := lines(
		eventrules.Begin{T: "begin", V: 1, Op: "query", Rules: 1, AgentVersion: "9.9.9", Clock: time.Now().UTC().Format(time.RFC3339Nano)},
		ev,
		eventrules.End{T: "end", Complete: true, Returned: 1, Read: 1, StoppedBy: "end", Cursor: &eventrules.Cursor{Channels: []eventrules.ChannelCursor{{Channel: "System", Record: 77, Done: true}}}},
	)
	if err := pc.ac.Result(ctx, qp.RunID, agentproto.ResultRequest{Status: agentproto.RunSucceeded, ExitCode: &zero, Result: qres, AgentVersion: "9.9.9"}); err != nil {
		t.Fatal(err)
	}
	r = tech.expect(http.StatusOK, "GET", "/api/v1/job-runs/"+q.RunID+"/eventlog/export?format=jsonl&records=System:77", nil, nil)
	if !strings.Contains(string(r.body), `"record":77`) || r.header.Get("Content-Type") != "application/x-ndjson" {
		t.Errorf("jsonl %q", r.body)
	}
	wantStatus(t, tech.do("GET", "/api/v1/job-runs/"+q.RunID+"/eventlog/export?format=csv&records=System:1", nil), http.StatusConflict, "nothing_to_export")
	wantStatus(t, other.do("GET", "/api/v1/job-runs/"+q.RunID+"/eventlog/export?format=csv", nil), http.StatusForbidden, "forbidden")

	// The space the files may take is a Super Administrator's.
	var lim struct {
		Used  int64 `json:"used"`
		Limit int64 `json:"limit"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/settings/eventlog-files", nil, &lim)
	if lim.Limit != 10<<30 || lim.Used < 1 {
		t.Errorf("limit %+v", lim)
	}
	admin.expect(http.StatusOK, "PUT", "/api/v1/settings/eventlog-files", map[string]any{"limit": 20 << 30}, &lim)
	if lim.Limit != 20<<30 {
		t.Errorf("new limit %+v", lim)
	}
	wantStatus(t, admin.do("PUT", "/api/v1/settings/eventlog-files", map[string]any{"limit": 5}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, tech.do("GET", "/api/v1/settings/eventlog-files", nil), http.StatusForbidden, "forbidden")
	wantStatus(t, tech.do("PUT", "/api/v1/settings/eventlog-files", map[string]any{"limit": 20 << 30}), http.StatusForbidden, "forbidden")
}
