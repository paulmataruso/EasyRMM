package linuxssh

import (
	"context"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

func TestSettingChecks(t *testing.T) {
	for name, c := range map[string]struct {
		p  map[string]any
		ok bool
	}{
		"listen ip":          {map[string]any{"listenAddress": "10.0.0.1,[::1]"}, true},
		"listen name":        {map[string]any{"listenAddress": "host.example.com:2222"}, true},
		"listen bad":         {map[string]any{"listenAddress": "bad host!"}, false},
		"listen bad port":    {map[string]any{"listenAddress": "10.0.0.1:99999"}, false},
		"max startups":       {map[string]any{"maxStartups": "10:30:100"}, true},
		"max startups rate":  {map[string]any{"maxStartups": "10:300:100"}, false},
		"max startups order": {map[string]any{"maxStartups": "100:30:10"}, false},
		"ports":              {map[string]any{"ports": "22,2222"}, true},
		"port high":          {map[string]any{"ports": "70000"}, false},
	} {
		if (checkSettings(c.p) == nil) != c.ok {
			t.Errorf("%s: accepted %v", name, !c.ok)
		}
	}
	if validHostname("") || validHostname("a_b") || !validHostname("a-b.c") {
		t.Error("hostname check")
	}
}

func TestStripAndLastResult(t *testing.T) {
	g := Generated{Sealed: []SealedKey{{Enc: "a", CT: "b"}}}
	stripGenerated(&g)
	a := Applied{Sealed: []SealedKey{{Enc: "a", CT: "b"}}}
	stripApplied(&a)
	if g.Sealed[0].Enc != "" || a.Sealed[0].CT != "" {
		t.Error("sealed bytes kept")
	}
	if _, err := lastResult("no result here"); err == nil {
		t.Error("output without a result line was read")
	}
	if _, err := lastResult(winmod.ResultPrefix + `{"ok":false}`); err == nil {
		t.Error("a failed result was read as data")
	}
	if d, err := lastResult("noise\n" + winmod.ResultPrefix + `{"ok":true,"data":{"a":1}}`); err != nil || string(d) != `{"a":1}` {
		t.Errorf("%s %v", d, err)
	}
	if _, err := New().AddAuthorizedKey(context.Background(), access.Caller{}, uuid.Nil, "a", "b"); err == nil {
		t.Error("an unwired service deployed a key")
	}
	if j := controlJob(changes.Change{ID: uuid.New()}, "change_keep", "x"); j.Kind != jobs.KindLinuxSSH || !strings.Contains(string(j.Params), `"action":"change_keep"`) {
		t.Errorf("control job: %s", j.Params)
	}
}
