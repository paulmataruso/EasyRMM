package client

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// answers is a server that checks the signature, records the last body it was sent, and answers
// each path as the test says: a status and a body.
type answers struct {
	pub    ed25519.PublicKey
	status map[string]int
	body   map[string]string
	got    map[string]string
}

func (a *answers) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	b, _ := io.ReadAll(r.Body)
	if p, err := agentproto.Parse(r.Header.Get("Authorization")); err != nil || !p.Verify(a.pub, r.Method, r.RequestURI, b) {
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = io.WriteString(w, `{"error":{"code":"agent_unauthorized","message":"The request signature is not valid."}}`)
		return
	}
	a.got[r.URL.Path] = string(b)
	if s := a.status[r.URL.Path]; s != 0 {
		w.WriteHeader(s)
	}
	_, _ = io.WriteString(w, a.body[r.URL.Path])
}

// TestCallsTheServerAnswers: each call of the agent to the server, signed, with what it sends, what comes back,
// and what a refusal, a server without the endpoint and a closed server look like to the caller.
func TestCallsTheServerAnswers(t *testing.T) {
	pub, key, _ := ed25519.GenerateKey(rand.Reader)
	a := &answers{pub: pub, status: map[string]int{}, body: map[string]string{}, got: map[string]string{}}
	srv := httptest.NewServer(a)
	t.Cleanup(srv.Close)
	c, err := New(Options{Server: srv.URL, Version: "9.9"})
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	refused := `{"error":{"code":"refused","message":"no"}}`

	type call struct {
		name string
		path string
		ok   string // the server's answer when all is well
		run  func() error
		sent string // what the server must have received
	}
	var pkg strings.Builder
	calls := []call{
		{"Package", agentproto.PathSoftwarePackage("pkg-1"), "the package", func() error {
			pkg.Reset()
			return c.Package(ctx, "pkg-1", &pkg)
		}, ""},
		{"LiveOutput", agentproto.PathJobLiveOutput("r1"), `{}`, func() error {
			return c.LiveOutput(ctx, "r1", agentproto.LiveOutputRequest{Position: 3, Tail: "abc"})
		}, `"tail":"abc"`},
		{"Removed", agentproto.PathRemoved, `{}`, func() error {
			return c.Removed(ctx, agentproto.RemovedReport{ID: "rm-1", Removed: true})
		}, `"id":"rm-1"`},
		{"Uninstalled", agentproto.PathUninstalled, `{}`, func() error {
			return c.Uninstalled(ctx, agentproto.UninstalledReport{Installer: "deb"})
		}, `"installer":"deb"`},
		{"CollectedLogs", agentproto.PathCollectedLogs, `{"seq":9,"refused":1}`, func() error {
			ack, err := c.CollectedLogs(ctx, agentproto.CollectedBatch{Blocks: []agentproto.CollectedBlock{}})
			if err == nil && (ack.Seq != 9 || ack.Refused != 1) {
				t.Errorf("collected-logs ack: %+v", ack)
			}
			return err
		}, `"blocks"`},
		{"EscrowVolumes", agentproto.PathEscrowVolumes, `{"need":[],"watch":true}`, func() error {
			ans, err := c.EscrowVolumes(ctx, agentproto.EscrowVolumesReport{Volumes: []agentproto.EscrowVolume{}})
			if err == nil && !ans.Watch {
				t.Errorf("escrow volumes answer: %+v", ans)
			}
			return err
		}, `"volumes"`},
		{"EscrowUpload", agentproto.PathEscrow, `{"state":"verified"}`, func() error {
			ans, err := c.EscrowUpload(ctx, agentproto.EscrowRecord{VolumeID: "C:", ProtectorID: "p-1", Kind: "recovery_password"})
			if err == nil && ans.State != "verified" {
				t.Errorf("escrow answer: %+v", ans)
			}
			return err
		}, `"protectorId":"p-1"`},
		{"BMCTargets", agentproto.PathBMCTargets, `{"targets":[{"id":"b-1","address":"https://10.0.0.5"}]}`, func() error {
			out, err := c.BMCTargets(ctx)
			if err == nil && (len(out.Targets) != 1 || out.Targets[0].ID != "b-1") {
				t.Errorf("bmc targets: %+v", out)
			}
			return err
		}, `{}`},
		{"BMCReadings", agentproto.PathBMCReadings, `{}`, func() error {
			return c.BMCReadings(ctx, agentproto.BMCReadings{Readings: []agentproto.BMCReading{{ID: "b-1"}}})
		}, `"id":"b-1"`},
	}

	// Before the agent has an identity nothing is sent.
	for _, tc := range calls {
		if err := tc.run(); err == nil || !strings.Contains(err.Error(), "not enrolled") {
			t.Errorf("%s before enrolling: %v", tc.name, err)
		}
	}
	c.SetIdentity("dev-1", key)

	for _, tc := range calls {
		t.Run(tc.name, func(t *testing.T) {
			a.status[tc.path], a.body[tc.path] = 0, tc.ok
			if err := tc.run(); err != nil {
				t.Fatalf("all is well: %v", err)
			}
			if tc.sent != "" && !strings.Contains(a.got[tc.path], tc.sent) {
				t.Errorf("the server received %q, want it to hold %q", a.got[tc.path], tc.sent)
			}
			a.status[tc.path], a.body[tc.path] = http.StatusUnprocessableEntity, refused
			if err := tc.run(); Code(err) != "refused" {
				t.Errorf("refused: %v", err)
			}
			a.status[tc.path], a.body[tc.path] = http.StatusNotFound, ""
			var e *Error
			if err := tc.run(); !errors.As(err, &e) || e.Status != http.StatusNotFound {
				t.Errorf("a server without the endpoint: %v", err)
			}
		})
	}
	if pkg.Len() != 0 {
		t.Errorf("a package that was refused left %q behind", pkg.String())
	}

	// An answer that is not JSON is an error for the caller, not a panic.
	a.status[agentproto.PathCollectedLogs], a.body[agentproto.PathCollectedLogs] = 0, "not json"
	if _, err := c.CollectedLogs(ctx, agentproto.CollectedBatch{}); err == nil || !strings.Contains(err.Error(), "reading the server's answer") {
		t.Errorf("an answer that is not JSON: %v", err)
	}

	// A closed server: every call fails.
	srv.Close()
	for _, tc := range calls {
		if err := tc.run(); err == nil {
			t.Errorf("%s to a closed server succeeded", tc.name)
		}
	}
}
