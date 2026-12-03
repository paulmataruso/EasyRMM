package recovery

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
)

// Repair also installs a missing EasyPatch agent, or checks its link again
// (ADR-0096: every device has both agents).
func TestDecideInstallsAMissingPatchingAgent(t *testing.T) {
	// The EasyRMM agent runs; the device has no linked EasyPatch agent.
	base := Facts{Enrolled: true, RMMUp: true, HasKey: true, HasPatching: true, PatchState: devices.PatchingAbsent}
	with := func(f func(*Facts)) Facts { c := base; f(&c); return c }
	for name, c := range map[string]struct {
		f       Facts
		install bool
		repairs int
		refusal string
		summary string
	}{
		"missing":            {f: base, install: true, summary: "The EasyPatch agent is missing: the EasyRMM agent will install it"},
		"install failed":     {f: with(func(f *Facts) { f.PatchState = devices.PatchingInstallFailed }), install: true, summary: "will install it"},
		"not linked":         {f: with(func(f *Facts) { f.PatchState = devices.PatchingNotLinked }), install: true, summary: "check its link again"},
		"installing already": {f: with(func(f *Facts) { f.PatchState = devices.PatchingInstalling }), refusal: RefuseRunning},
		"linked":             {f: with(func(f *Facts) { f.PatchState = devices.PatchingLinked }), refusal: RefuseNothingDown},
		"not meant to have":  {f: with(func(f *Facts) { f.PatchState = devices.PatchingNotApplicable }), refusal: RefuseNothingDown},
		"no patching here":   {f: with(func(f *Facts) { f.HasPatching = false }), refusal: RefuseNothingDown},
		"mesh down too":      {f: with(func(f *Facts) { f.MeshExpected = true }), install: true, repairs: 1, summary: "restart MeshAgent"},
		"cannot sign":        {f: with(func(f *Facts) { f.HasKey = false }), refusal: RefuseNoJobKey},
		"device is leaving":  {f: with(func(f *Facts) { f.Leaving = true }), refusal: RefuseLeaving},
		"EasyRMM agent down": {f: with(func(f *Facts) { f.RMMUp = false }), refusal: RefuseNoRunning},
	} {
		p := Decide(c.f)
		if p.InstallPatching != c.install || len(p.Repairs) != c.repairs || p.Refusal != c.refusal || !strings.Contains(p.Summary, c.summary) {
			t.Errorf("%s: plan = %+v, want install %v, %d repairs, refusal %q, summary with %q", name, p, c.install, c.repairs, c.refusal, c.summary)
		}
	}
	// With the EasyRMM agent down, the install waits for it and says so.
	down := with(func(f *Facts) { f.RMMUp, f.PatchExpected, f.PatchUp = false, true, true })
	if p := Decide(down); p.InstallPatching || len(p.Repairs) != 1 || p.Repairs[0].Target != agentproto.TargetEasyRMMAgent ||
		!strings.Contains(p.Summary, "The EasyPatch agent is missing too") {
		t.Errorf("EasyRMM agent down, patching agent running: %+v", p)
	}
}
