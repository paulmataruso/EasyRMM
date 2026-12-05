//go:build integration

package linuxfw

import (
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/agentreach"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// A rule that would block the agents' connection is refused before a job exists; the server tells the
// script where the agents connect; a refusal the script makes fails the run with its reason.
func TestAgentGuardOnStart(t *testing.T) {
	f := newFixture(t)
	admin := f.user("guard@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	lnx := f.device(f.hq, "GUARD-LNX", "linux")
	f.svc.SetServerEndpoints([]agentreach.Endpoint{{Host: "203.0.113.10", Port: 443}, {Host: "203.0.113.10", Port: 4443}})

	bad := &Rule{Action: "deny", Direction: "out", Protocol: "tcp", Port: "443"}
	_, err := f.svc.Start(f.ctx, admin, lnx, Params{Action: ActionRuleAdd, Rule: bad})
	if e, ok := apperr.As(err); !ok || e.Code != CodeWouldCutAgent {
		t.Fatalf("a deny of the server's port: %v", err)
	}
	if n := f.str(`SELECT count(*)::text FROM jobs WHERE kind = 'linux_firewall'`); n != "0" {
		t.Errorf("%s jobs were made for a refused rule", n)
	}
	_, err = f.svc.CreateTemplate(f.ctx, admin, TemplateInput{OrganizationID: f.acme, Name: "bad", Backend: "nftables", Rules: []Rule{*bad}})
	if e, ok := apperr.As(err); !ok || e.Code != CodeWouldCutAgent {
		t.Fatalf("a template with that rule: %v", err)
	}

	fine := &Rule{Action: "deny", Direction: "out", Protocol: "tcp", Port: "25"}
	j, err := f.svc.Start(f.ctx, admin, lnx, Params{Action: ActionRuleAdd, Rule: fine})
	if err != nil {
		t.Fatal(err)
	}
	resp, err := f.jobs.Poll(f.ctx, lnx, nil)
	if err != nil || len(resp.Jobs) != 1 {
		t.Fatalf("poll %+v, %v", resp, err)
	}
	p, err := agentproto.VerifyJob(f.pub, resp.Jobs[0], lnx.String(), time.Now())
	if err != nil || !slices.Contains(p.Args, "srv=203.0.113.10:443") || !slices.Contains(p.Args, "srv=203.0.113.10:4443") {
		t.Fatalf("the script is not told where the agents connect: %q, %v", p.Args, err)
	}

	// The script refused on the computer (it knows the live rules): the run fails and says why.
	refused := `{"action":"rule_add","ok":false,"error":"That rule would cut this computer off from EasyRMM: x.","code":"would_cut_agent","message":"","backend":"nftables","layer":"nftables","active":true,"version":"","available":["nftables"],"persistent":null,"note":""}`
	run := f.finish(admin, j, lnx, result(refused))
	if status, msg := f.runStatus(run); status != "failed" || !strings.Contains(msg, "would_cut_agent") || !strings.Contains(msg, "cut this computer off from EasyRMM") {
		t.Errorf("run %s: %q", status, msg)
	}
}
