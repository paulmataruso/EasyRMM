package jobs

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// payloadServer is the server's copy of the files, with a break after the first bytes of a file when cut is set.
type payloadServer struct {
	files map[string][]byte
	cut   int
	asked []string
	offs  []int64
}

func (p *payloadServer) OfficePayloadFile(_ context.Context, _, name string, offset int64, w io.Writer) error {
	p.asked = append(p.asked, name)
	p.offs = append(p.offs, offset)
	b, ok := p.files[name]
	if !ok {
		return errors.New("no such file")
	}
	b = b[offset:]
	if p.cut > 0 && len(b) > p.cut {
		_, _ = w.Write(b[:p.cut])
		p.cut = 0
		return io.ErrUnexpectedEOF
	}
	_, _ = w.Write(b)
	return nil
}

func manifest(files map[string][]byte) *agentproto.OfficePayload {
	pl := &agentproto.OfficePayload{ID: "6f1c7c5e-3c1f-4a52-9b53-0d6a5c0c0d11", Build: "16.0.20625.20206"}
	for name, b := range files {
		sum := sha256.Sum256(b)
		pl.Files = append(pl.Files, agentproto.OfficePayloadFile{Name: name, Size: int64(len(b)), SHA256: hex.EncodeToString(sum[:])})
	}
	return pl
}

func officeJob(arg map[string]any) agentproto.JobPayload {
	b, _ := json.Marshal(arg)
	return agentproto.JobPayload{Shell: agentproto.ShellPowerShell, Script: "function Invoke-OfficeMain {}", Args: []string{base64.StdEncoding.EncodeToString(b)}, TimeoutSeconds: 14400}
}

func TestOfficePayloadStaged(t *testing.T) {
	payloadBackoff = time.Millisecond
	files := map[string][]byte{
		"Office/Data/v64.cab":                                bytes.Repeat([]byte("v"), 500),
		"Office/Data/16.0.20625.20206/stream.x64.x-none.dat": bytes.Repeat([]byte("s"), 5000),
	}
	pl := manifest(files)
	src := &payloadServer{files: files, cut: 1200}
	var got agentproto.JobPayload
	var seenDir string
	next := func(_ context.Context, p agentproto.JobPayload, _ string) agentproto.ResultRequest {
		got = p
		raw, _ := base64.StdEncoding.DecodeString(p.Args[0])
		var a map[string]any
		_ = json.Unmarshal(raw, &a)
		seenDir, _ = a["sourcePath"].(string)
		// The files are there, whole, when the script starts.
		for name, b := range files {
			if on, err := os.ReadFile(filepath.Join(seenDir, filepath.FromSlash(name))); err != nil || !bytes.Equal(on, b) {
				t.Errorf("%s is not staged: %v", name, err)
			}
		}
		if _, has := a["payload"]; has {
			t.Error("the manifest was left in the script's argument")
		}
		return agentproto.ResultRequest{Status: agentproto.RunSucceeded}
	}
	work := t.TempDir()
	res := WithOfficePayload(next, src)(context.Background(), officeJob(map[string]any{"action": "install", "version": "16.0.20625.20206", "timeoutSeconds": 14400, "payload": pl}), work)
	if res.Status != agentproto.RunSucceeded {
		t.Fatalf("result: %+v", res)
	}
	// The broken connection was resumed from where it stopped, not started again.
	var resumed bool
	for i, n := range src.asked {
		if strings.HasSuffix(n, ".dat") && src.offs[i] == 1200 {
			resumed = true
		}
	}
	if !resumed {
		t.Errorf("the file was not resumed: %v %v", src.asked, src.offs)
	}
	if seenDir == "" || !strings.HasPrefix(seenDir, work) {
		t.Errorf("source path %q is not under the working folder", seenDir)
	}
	if got.TimeoutSeconds > 14400 || got.TimeoutSeconds < 14000 {
		t.Errorf("the script's time: %d", got.TimeoutSeconds)
	}
	// The files go with the run.
	if _, err := os.Stat(seenDir); !os.IsNotExist(err) {
		t.Errorf("the staged files were left: %v", err)
	}
}

func TestOfficePayloadRefusals(t *testing.T) {
	payloadBackoff = time.Millisecond
	payloadRetries = 1
	defer func() { payloadRetries = 4 }()
	ran := false
	next := func(context.Context, agentproto.JobPayload, string) agentproto.ResultRequest {
		ran = true
		return agentproto.ResultRequest{Status: agentproto.RunSucceeded}
	}
	files := map[string][]byte{"Office/Data/v64.cab": []byte("hello world")}
	good := manifest(files)
	run := func(pl *agentproto.OfficePayload, src PayloadSource) agentproto.ResultRequest {
		ran = false
		return WithOfficePayload(next, src)(context.Background(), officeJob(map[string]any{"action": "install", "payload": pl}), t.TempDir())
	}

	// A file that is not what the signed manifest says is refused, and the script never runs.
	wrong := map[string][]byte{"Office/Data/v64.cab": []byte("HELLO WORLD")}
	if res := run(good, &payloadServer{files: wrong}); res.Status != agentproto.RunFailed || ran || !strings.Contains(res.Error, "SHA-256") {
		t.Errorf("wrong hash: %+v ran=%v", res, ran)
	}
	if res := run(good, &payloadServer{files: map[string][]byte{"Office/Data/v64.cab": []byte("short")}}); res.Status != agentproto.RunFailed || ran {
		t.Errorf("wrong size: %+v", res)
	}
	if res := run(good, &payloadServer{files: map[string][]byte{"Office/Data/v64.cab": []byte("hello world and more")}}); res.Status != agentproto.RunFailed || ran {
		t.Errorf("a longer body: %+v", res)
	}
	// Names the agent will not write: a path out of the folder, a name outside the layout, a duplicate, nothing, a bad hash.
	for name, mut := range map[string]func(*agentproto.OfficePayload){
		"dot-dot":   func(p *agentproto.OfficePayload) { p.Files[0].Name = "Office/Data/../../evil.dll" },
		"outside":   func(p *agentproto.OfficePayload) { p.Files[0].Name = "Windows/System32/x.dll" },
		"absolute":  func(p *agentproto.OfficePayload) { p.Files[0].Name = "/Office/Data/x" },
		"backslash": func(p *agentproto.OfficePayload) { p.Files[0].Name = `Office\Data\x` },
		"duplicate": func(p *agentproto.OfficePayload) { p.Files = append(p.Files, p.Files[0]) },
		"none":      func(p *agentproto.OfficePayload) { p.Files = nil },
		"bad hash":  func(p *agentproto.OfficePayload) { p.Files[0].SHA256 = "zz" },
		"huge":      func(p *agentproto.OfficePayload) { p.Files[0].Size = agentproto.MaxOfficePayloadFile + 1 },
		"bad id":    func(p *agentproto.OfficePayload) { p.ID = "../x" },
	} {
		pl := manifest(files)
		mut(pl)
		src := &payloadServer{files: files}
		if res := run(pl, src); res.Status != agentproto.RunFailed || ran || len(src.asked) != 0 {
			t.Errorf("%s: %+v ran=%v asked=%v", name, res, ran, src.asked)
		}
	}
	// A server that cannot be reached fails the job, with a sentence.
	if res := run(good, &payloadServer{files: map[string][]byte{}}); res.Status != agentproto.RunFailed || ran || !strings.HasSuffix(res.Error, ".") {
		t.Errorf("unreachable: %+v", res)
	}
	// Nothing to fetch with.
	if res := run(good, nil); res.Status != agentproto.RunFailed || ran {
		t.Errorf("no source: %+v", res)
	}
}

func TestOfficePayloadIgnoresOtherJobs(t *testing.T) {
	var n int
	next := func(context.Context, agentproto.JobPayload, string) agentproto.ResultRequest {
		n++
		return agentproto.ResultRequest{Status: agentproto.RunSucceeded}
	}
	w := WithOfficePayload(next, &payloadServer{})
	// An Office job without a payload (Microsoft's CDN), another script, and a native job.
	plain := officeJob(map[string]any{"action": "install"})
	other := agentproto.JobPayload{Shell: agentproto.ShellPowerShell, Script: "Write-Host hi", Args: []string{`{"payload":{"id":"x","files":[]}}`}}
	native := agentproto.JobPayload{Shell: agentproto.ShellNative, Script: "x"}
	for _, p := range []agentproto.JobPayload{plain, other, native} {
		if res := w(context.Background(), p, t.TempDir()); res.Status != agentproto.RunSucceeded {
			t.Fatalf("%+v", res)
		}
	}
	if n != 3 {
		t.Fatalf("%d jobs reached the executor, want 3", n)
	}
	// The argument of a job that is not staged is passed on as it came.
	var seen string
	w = WithOfficePayload(func(_ context.Context, p agentproto.JobPayload, _ string) agentproto.ResultRequest {
		seen = p.Args[0]
		return agentproto.ResultRequest{Status: agentproto.RunSucceeded}
	}, &payloadServer{})
	w(context.Background(), plain, t.TempDir())
	if seen != plain.Args[0] {
		t.Error("the argument of an install from Microsoft was changed")
	}
}
