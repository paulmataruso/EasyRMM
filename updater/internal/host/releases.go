package host

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"slices"
	"time"

	"github.com/paulmataruso/easyrmm/updater/internal/fetch"
	"github.com/paulmataruso/easyrmm/updater/internal/release"
)

// ReleasesFile is the status directory's list of what the channel offers,
// for the console's Updates page (ADR-0052, feature 4b): what
// `easyrmm-updater check` sees, one entry per version, each verified as an
// upgrade verifies it. The hourly run, a console "check" request and an
// upgrade refresh it.
const ReleasesFile = "releases.json"

// Limits on the list: the newest versions only, each verified, and notes of
// a bounded length (they are text for people, written on a release page).
const (
	maxListedReleases = 6
	maxNotesRunes     = 4000
)

// Relations of a listed version to the running one.
const (
	RelationNewer   = "newer"
	RelationRunning = "running"
	RelationOlder   = "older"
)

// firstStatus writes status.json where there is none yet. Attempts write it,
// but the console takes a host without one to have no updater and offers
// nothing there, Check now and Upgrade included: without this a fresh
// install could never be upgraded from the console. listed is nil when the
// channel could not be read.
func (u *Updater) firstStatus(d *deployment, listed *Releases) error {
	if _, err := os.Lstat(statusDirOf(d.dataRoot).path(StatusFile)); !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	st, err := loadState(u.StateDir)
	if err != nil {
		return err
	}
	if st.Running == "" && listed != nil && listed.Running != "" {
		// For the page only: state.json records what the updater brought up.
		shown := *st
		shown.Running = listed.Running
		st = &shown
	}
	return u.writeStatus(st, d)
}

// ReleaseInfo is one version of the channel.
type ReleaseInfo struct {
	Version string `json:"version"`
	// Kind is "release", "release candidate" or "edge build".
	Kind     string `json:"kind"`
	Relation string `json:"relation"`
	// Verified: its manifest matches its attestation. Problem says why not.
	Verified bool   `json:"verified"`
	Problem  string `json:"problem,omitempty"`
	Commit   string `json:"commit,omitempty"`
	Notes    string `json:"notes,omitempty"`
	// Failed: it failed or was rolled back before.
	Failed bool `json:"failed,omitempty"`
	// Stop is the required upgrade stop to install first, when the running
	// version is below the one this version names.
	Stop string `json:"stop,omitempty"`
}

// Releases is releases.json.
type Releases struct {
	Checked  time.Time     `json:"checked"`
	Channel  string        `json:"channel"`
	Running  string        `json:"running,omitempty"`
	Releases []ReleaseInfo `json:"releases"`
	// Error is why the channel could not be read at Checked; the list is
	// then the one before.
	Error string `json:"error,omitempty"`
}

// RefreshReleases looks at the channel and writes releases.json. It changes
// nothing that runs and takes no lock.
func (u *Updater) RefreshReleases(ctx context.Context) error {
	d, err := u.openDeployment()
	if err != nil {
		return err
	}
	sd := statusDirOf(d.dataRoot)
	out, err := u.listReleases(ctx, d)
	// Also when the channel cannot be read: the console must still say why.
	if serr := u.firstStatus(d, out); serr != nil {
		return serr
	}
	if err != nil {
		// Keep the list that was there, and say why it is not fresh.
		prev := sd.readReleases()
		if prev == nil {
			prev = &Releases{Channel: string(u.Config.Channel), Releases: []ReleaseInfo{}}
		}
		prev.Error = err.Error()
		if werr := sd.writeJSON(ReleasesFile, prev); werr != nil {
			return werr
		}
		return err
	}
	return sd.writeJSON(ReleasesFile, out)
}

func (u *Updater) listReleases(ctx context.Context, d *deployment) (*Releases, error) {
	st, err := loadState(u.StateDir)
	if err != nil {
		return nil, err
	}
	vs, err := u.runningVersions(ctx, d, st)
	if err != nil {
		return nil, err
	}
	running := vs.high()
	offered, err := u.Source.Versions(ctx)
	if err != nil {
		return nil, err
	}
	var in []release.Version
	for _, v := range offered {
		if u.Config.Channel.Admits(v.Kind()) {
			in = append(in, v)
		}
	}
	slices.SortFunc(in, func(a, b release.Version) int { return b.Compare(a) })
	if len(in) > maxListedReleases {
		in = in[:maxListedReleases]
	}
	var notes map[string]string
	if n, ok := u.Source.(fetch.Noter); ok {
		if notes, err = n.Notes(ctx); err != nil {
			u.Log.Warn("could not read the release notes", "error", err)
		}
	}
	out := &Releases{Checked: u.now(), Channel: string(u.Config.Channel), Running: running.String(), Releases: []ReleaseInfo{}}
	for _, v := range in {
		ri := ReleaseInfo{Version: v.String(), Kind: kindName(v.Kind()), Relation: RelationNewer, Failed: st.HasFailed(v.String())}
		switch c := v.Compare(running); {
		case running.IsZero():
		case c == 0:
			ri.Relation = RelationRunning
		case c < 0:
			ri.Relation = RelationOlder
		}
		ri.Notes = limitRunes(notes[v.String()], maxNotesRunes)
		m, err := u.verified(ctx, v, u.Config.Channel)
		switch {
		case ctx.Err() != nil:
			return nil, ctx.Err()
		case err != nil:
			ri.Problem = err.Error()
		default:
			ri.Verified, ri.Commit = true, m.Commit
			if needsStop(u.floor(vs), m.UpgradeFrom) {
				ri.Stop = u.stopError(ctx, vs, choice{target: v, channel: u.Config.Channel}, m).Stop.String()
			}
		}
		out.Releases = append(out.Releases, ri)
	}
	return out, nil
}

func kindName(k release.Kind) string {
	switch k {
	case release.KindRelease:
		return "release"
	case release.KindCandidate:
		return "release candidate"
	case release.KindEdge:
		return "edge build"
	}
	return fmt.Sprint(k)
}

func limitRunes(s string, n int) string {
	if r := []rune(s); len(r) > n {
		return string(r[:n]) + "…"
	}
	return s
}
