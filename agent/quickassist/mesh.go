package quickassist

import (
	"context"
	"encoding/hex"
	"fmt"
	"io"
	"log/slog"
	"path/filepath"
	"runtime"
	"time"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/agent/meshagent"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// meshRun is the MeshAgent a session starts, with the exact identity it
// was given.
type meshRun struct {
	mgr    *meshagent.Manager
	name   string
	dir    string
	cancel context.CancelFunc
	// downloadStarted and preparedAt are when the download began and when the
	// program was in place, before the accept when the runner was in time.
	downloadStarted, preparedAt time.Time
}

// serviceName is the per-session identity (ADR-0071, ADR-0080): its folder,
// database, node key, registry key and certificate subject all follow from
// it, and it is never "Mesh Agent" or "EasyRMMMeshAgent".
func serviceName(sessionID string) string {
	id := sessionID
	b, _ := hex.DecodeString(stripDashes(sessionID))
	if len(b) >= 4 {
		id = hex.EncodeToString(b[:4])
	}
	return "EasyRMMQA-" + id
}

func stripDashes(s string) string {
	out := make([]byte, 0, len(s))
	for i := 0; i < len(s); i++ {
		if s[i] != '-' {
			out = append(out, s[i])
		}
	}
	return string(out)
}

// nodeIDEvery is how often the runner looks for MeshAgent's node id.
const nodeIDEvery = 250 * time.Millisecond

// prepareMesh downloads our MeshAgent, checks the server's signature on it and
// on its settings, gives the settings this session's name and tag, and puts
// both in the session's folder. It starts nothing and gives nobody any
// control, so it runs while the technician has not accepted yet; start runs it
// after the accept. Nothing is installed.
func prepareMesh(ctx context.Context, c *client.Client, cf *confiner, dir string, res *client.QAEnrollResult) (*meshRun, error) {
	key, err := agentproto.DecodeKey(res.JobKey)
	if err != nil {
		return nil, fmt.Errorf("the server's key: %w", err)
	}
	settings, sig, err := c.MeshSettings(ctx)
	if err != nil {
		return nil, fmt.Errorf("fetching MeshAgent's settings: %w", err)
	}
	if err := sig.Verify(agentproto.Keys{key}); err != nil {
		return nil, fmt.Errorf("MeshAgent's settings are not signed by the server: %w", err)
	}
	name := serviceName(res.SessionID)
	settings = meshagent.WithServiceName(settings, name)
	settings = append(settings, []byte("\nTag="+stripDashes(res.SessionID)+"\n")...)
	mdir := filepath.Join(dir, "mesh")
	m := meshagent.NewManager(mdir, meshagent.ModeAdHoc, nil, slog.New(slog.NewTextHandler(io.Discard, nil)))
	m.Confine, m.Started = cf.Confine, cf.Started
	downloadStarted := time.Now()
	err = m.Stage(ctx, func(w io.Writer) error {
		sig, err := c.MeshAgent(ctx, runtime.GOOS, runtime.GOARCH, w)
		if err != nil {
			return err
		}
		return sig.Verify(agentproto.Keys{key})
	}, settings)
	if err != nil {
		return nil, err
	}
	return &meshRun{mgr: m, name: name, dir: mdir, downloadStarted: downloadStarted, preparedAt: time.Now()}, nil
}

// start runs the prepared MeshAgent as a confined child with "meshagent
// connect" and reports the node to the server once MeshAgent has made its
// identity. allowed is when the user clicked Allow and told when the runner
// heard of the technician's accept.
func (r *meshRun) start(ctx context.Context, c *client.Client, allowed, told time.Time) error {
	steps := client.QAMeshSteps{}
	since := func() int64 { return max(1, time.Since(told).Milliseconds()) }
	// ago is how long before now a moment was, and 0 (not sent) for no moment.
	ago := func(t time.Time) int64 {
		if t.IsZero() {
			return 0
		}
		return max(1, time.Since(t).Milliseconds())
	}
	ctx, cancel := context.WithCancel(ctx)
	if err := r.mgr.Start(ctx); err != nil {
		cancel()
		return err
	}
	r.cancel = cancel
	steps.MeshStartedMs = since()
	go func() {
		// MeshAgent creates its identity within seconds of its first start;
		// the file is looked for every 250 ms so no time is lost.
		for i := 0; i < 480; i++ {
			select {
			case <-ctx.Done():
				return
			case <-time.After(nodeIDEvery):
			}
			if id, err := r.mgr.NodeID(ctx); err == nil && id != "" {
				steps.NodeIDFoundMs = since()
				steps.AllowAgoMs, steps.DownloadStartedAgoMs, steps.DownloadDoneAgoMs = ago(allowed), ago(r.downloadStarted), ago(r.preparedAt)
				_ = c.QAMesh(ctx, id, steps)
				return
			}
		}
	}()
	return nil
}

// stop ends the MeshAgent child by the exact image path in the session
// folder (never by name) and removes what it made outside that folder.
func (r *meshRun) stop(ctx context.Context) []string {
	if r == nil {
		return nil
	}
	if r.cancel != nil {
		r.cancel()
	}
	r.mgr.Stop()
	return removeNodeKeys(r.name)
}
