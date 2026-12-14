//go:build integration

package recovery

import (
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/easypatch/eptest"
)

// A device whose self-update went wrong still runs the build of the release
// before the server's: its recovery copy is repaired when this server bundled
// that build, and refused when it is a build this server never published.
func TestARecoveryCopyOfABuildOfAnEarlierReleaseIsRepairedWhenThisServerBundledIt(t *testing.T) {
	const current = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
	run := func(t *testing.T, record bool) (*patched, uuid.UUID) {
		p := newPatched(t)
		d := p.silent("pc") // runs recoveryHash, an earlier release's build
		// The server was upgraded: it bundles only the current build now.
		p.svc.SetBuilds(func(_ uuid.UUID, platform, arch string) []string {
			if platform == "linux" && arch == "amd64" {
				return []string{current}
			}
			return nil
		})
		if record {
			// What the earlier release's start kept.
			if err := p.svc.RecordBuilds(p.ctx, []BuildRecord{
				{OS: "linux", Arch: "amd64", SHA256: strings.ToUpper(recoveryHash), Version: "1.0.0-rc.39", Stable: true},
				{OS: "linux", Arch: "arm64", SHA256: "aa" + recoveryHash[2:], Stable: true},
			}); err != nil {
				t.Fatal(err)
			}
		}
		if _, err := p.requestRMM(d); err != nil {
			t.Fatal(err)
		}
		p.move(0)
		p.dispatch()
		jobs := p.companionJobs()
		if len(jobs) != 1 {
			t.Fatalf("restart jobs = %d", len(jobs))
		}
		p.ep.SetJobResult(jobs[0].ID, "Completed", "restarted", "", "")
		p.move(time.Minute)
		p.dispatch()
		p.move(time.Minute + ManualWait + time.Second)
		if err := p.svc.Advance(p.ctx); err != nil {
			t.Fatal(err)
		}
		p.dispatch()
		return p, d
	}
	t.Run("a build this server bundled before gets the repair step with its hash", func(t *testing.T) {
		p, _ := run(t, true)
		jobs := p.companionJobs()
		if len(jobs) != 2 || jobs[1].Companion != (eptest.CompanionRequest{Target: "easyrmm-agent", Step: "repair", ExpectedSHA256: recoveryHash}) {
			t.Fatalf("jobs = %+v", jobs)
		}
	})
	t.Run("a build this server never published is refused", func(t *testing.T) {
		p, d := run(t, false)
		if len(p.companionJobs()) != 1 {
			t.Fatalf("a repair job for an unknown build: %d jobs", len(p.companionJobs()))
		}
		got := p.latest(d)
		if got.State != Failed || !strings.Contains(got.Error, "not one this server publishes") {
			t.Errorf("repair = %+v", got)
		}
	})
	t.Run("another platform or architecture does not count, and a dev-only build counts only in scope", func(t *testing.T) {
		p := newPatched(t)
		if err := p.svc.RecordBuilds(p.ctx, []BuildRecord{
			{OS: "linux", Arch: "arm64", SHA256: recoveryHash, Stable: true},
			{OS: "windows", Arch: "amd64", SHA256: recoveryHash, Stable: true},
			{OS: "linux", Arch: "amd64", SHA256: strings.Repeat("c", 64), Stable: false},
		}); err != nil {
			t.Fatal(err)
		}
		arch := "amd64"
		p.svc.SetBuilds(nil)
		var wrong, noScope bool
		if err := p.db.ReadTx(p.ctx, database.System, func(tx pgx.Tx) error {
			wrong = p.svc.publishes(p.ctx, tx, uuid.New(), "linux", &arch, recoveryHash)
			noScope = p.svc.publishes(p.ctx, tx, uuid.New(), "linux", &arch, strings.Repeat("c", 64))
			return nil
		}); err != nil {
			t.Fatal(err)
		}
		// With no dev scope every organization is in scope.
		if wrong || !noScope {
			t.Errorf("other platform/arch accepted = %v, dev-only build refused without a scope = %v", wrong, !noScope)
		}
	})
}
