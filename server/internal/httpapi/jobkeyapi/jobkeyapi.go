// Package jobkeyapi exposes rotating the server's job key (ADR-0057, slice 2):
// the ring, and starting, finishing and forgetting a rotation, replacing a lost
// key and recovering one. Every route needs settings.manage everywhere (super
// administrators); every change also needs step-up authentication (ADR-0055).
// No response carries a seed.
package jobkeyapi

import (
	"net/http"
	"slices"
	"strconv"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// API serves the routes.
type API struct {
	ring     *jobkeys.Ring
	sessions *httpapi.Sessions
	db       *database.DB
}

// New builds the API; sessions asks for the step-up.
func New(ring *jobkeys.Ring, sessions *httpapi.Sessions, db *database.DB) *API {
	return &API{ring: ring, sessions: sessions, db: db}
}

// Register mounts the routes.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, stepUp bool, h httpapi.HandlerFunc) {
		handler := httpapi.Handle(h)
		if stepUp {
			handler = a.sessions.RequireStepUp(handler)
		}
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(func(w http.ResponseWriter, r *http.Request) error {
			if !httpapi.Can(r, rbac.PermSettingsManage, rbac.Resource{}) {
				return apperr.Forbidden()
			}
			handler.ServeHTTP(w, r)
			return nil
		})))
	}
	r("GET /api/v1/settings/job-key", false, a.status)
	r("GET /api/v1/settings/job-key/devices", false, a.devices)
	// Whoever may view a device may read how to give its agent the key.
	mux.Handle("GET /api/v1/devices/{id}/job-key", httpapi.RequireActive(httpapi.Handle(a.device)))
	r("POST /api/v1/settings/job-key/rotate", true, a.rotate)
	r("POST /api/v1/settings/job-key/finish", true, a.finish)
	r("POST /api/v1/settings/job-key/forget", true, a.forget)
	r("POST /api/v1/settings/job-key/replace-lost", true, a.replaceLost)
	r("POST /api/v1/settings/job-key/recover", true, a.recoverKey)
}

// by is who asks: the signed-in person, through the console.
func by(r *http.Request) jobkeys.By {
	b := jobkeys.By{Actor: httpapi.Actor(r), Via: jobkeys.ViaConsole}
	if id := httpapi.IdentityFrom(r.Context()); id != nil {
		b.User = id.User.ID
	}
	return b
}

type keyView struct {
	Generation    int64      `json:"generation"`
	Fingerprint   string     `json:"fingerprint"`
	Reason        string     `json:"reason"`
	CreatedAt     time.Time  `json:"createdAt"`
	CutOverAt     *time.Time `json:"cutOverAt,omitempty"`
	CompromisedAt *time.Time `json:"compromisedAt,omitempty"`
	LostAt        *time.Time `json:"lostAt,omitempty"`
	SeedDeletedAt *time.Time `json:"seedDeletedAt,omitempty"`
	Held          bool       `json:"held"`
}

func view(k jobkeys.Key) keyView {
	return keyView{Generation: k.Generation, Fingerprint: k.Fingerprint(), Reason: string(k.Reason), CreatedAt: k.CreatedAt,
		CutOverAt: k.CutOverAt, CompromisedAt: k.CompromisedAt, LostAt: k.LostAt, SeedDeletedAt: k.SeedDeletedAt, Held: k.Held()}
}

func (a *API) status(w http.ResponseWriter, r *http.Request) error {
	var keys []keyView
	for _, k := range a.ring.Keys() {
		keys = append(keys, view(k))
	}
	instances, err := a.ring.Instances(r.Context())
	if err != nil {
		return err
	}
	type inst struct {
		ID       string    `json:"id"`
		Version  string    `json:"version"`
		Started  time.Time `json:"startedAt"`
		Reloaded time.Time `json:"reloadedAt"`
		Held     bool      `json:"held"`
	}
	servers := make([]inst, 0, len(instances))
	for _, i := range instances {
		servers = append(servers, inst{i.ID, i.Version, i.StartedAt, i.Reloaded, i.Held})
	}
	counts, _, err := a.ring.DeviceStates(r.Context(), "", 0, 0)
	if err != nil {
		return err
	}
	out := map[string]any{"floor": a.ring.Floor().Generation, "keys": keys, "servers": servers, "deviceStates": countsView(counts)}
	if k, ok := a.ring.Progress(); ok {
		reporting, total, err := a.ring.Reporting(r.Context(), k)
		if err != nil {
			return err
		}
		out["rotation"] = map[string]any{"generation": k.Generation, "reason": string(k.Reason), "startedAt": k.CreatedAt,
			"mayFinishAt": k.CreatedAt.Add(jobkeys.MinOverlap), "devicesReporting": reporting, "devicesTotal": total}
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) rotate(w http.ResponseWriter, r *http.Request) error {
	var in struct {
		Reason string `json:"reason"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	s, err := a.ring.Start(r.Context(), jobkeys.Reason(in.Reason), by(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, map[string]any{"key": view(s.Key), "markedCompromised": s.Compromised, "endedPlannedRotation": s.Ended})
	return nil
}

func (a *API) finish(w http.ResponseWriter, r *http.Request) error {
	var in struct {
		BackupTakenSinceStart bool `json:"backupTakenSinceStart"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	// The console never skips the 24 hours: only the host does.
	f, err := a.ring.Finish(r.Context(), jobkeys.FinishInput{BackupTaken: in.BackupTakenSinceStart, By: by(r)})
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"key": view(f.Key), "devicesMoved": f.Moved, "devicesNotMoved": f.NotMoved})
	return nil
}

func generation(w http.ResponseWriter, r *http.Request) (int64, error) {
	var in struct {
		Generation int64 `json:"generation"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return 0, err
	}
	if in.Generation < 1 {
		return 0, apperr.Invalid("generation", "Give the key's generation.")
	}
	return in.Generation, nil
}

func (a *API) forget(w http.ResponseWriter, r *http.Request) error {
	var in struct {
		Generation int64 `json:"generation"`
		// StrandDevices accepts that devices trusting only this key, or not yet
		// moved to a newer one, are left to be re-pinned by hand.
		StrandDevices bool `json:"strandDevices"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if in.Generation < 1 {
		return apperr.Invalid("generation", "Give the key's generation.")
	}
	n, err := a.ring.Forget(r.Context(), in.Generation, by(r), in.StrandDevices)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"devicesNeedingRepinning": n})
	return nil
}

func (a *API) replaceLost(w http.ResponseWriter, r *http.Request) error {
	lost, k, err := a.ring.ReplaceLost(r.Context(), by(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, map[string]any{"lost": lost, "key": view(k)})
	return nil
}

func (a *API) recoverKey(w http.ResponseWriter, r *http.Request) error {
	g, err := generation(w, r)
	if err != nil {
		return err
	}
	n, err := a.ring.Recover(r.Context(), g, by(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"devicesNoLongerNeedingRepinning": n})
	return nil
}

type stateCount struct {
	State   string `json:"state"`
	Devices int    `json:"devices"`
	Offline int    `json:"offline"`
}

func countsView(c jobkeys.StateCounts) []stateCount {
	out := make([]stateCount, 0, len(jobkeys.DeviceStates))
	for _, s := range jobkeys.DeviceStates {
		out = append(out, stateCount{State: string(s), Devices: c.Total[s], Offline: c.Offline[s]})
	}
	return out
}

// devices lists the enrolled devices of one state (all when none is named),
// offline ones first.
func (a *API) devices(w http.ResponseWriter, r *http.Request) error {
	state := jobkeys.DeviceState(r.URL.Query().Get("state"))
	if state != "" && !slices.Contains(jobkeys.DeviceStates, state) {
		return apperr.Invalid("state", "Unknown state.")
	}
	limit, err := httpapi.QueryCount(r, "limit", 100, 1, 500)
	if err != nil {
		return err
	}
	offset, err := httpapi.QueryCount(r, "offset", 0, 0, 1_000_000)
	if err != nil {
		return err
	}
	counts, rows, err := a.ring.DeviceStates(r.Context(), state, limit, offset)
	if err != nil {
		return err
	}
	type row struct {
		ID           uuid.UUID  `json:"id"`
		Name         string     `json:"name"`
		Organization string     `json:"organization"`
		State        string     `json:"state"`
		Online       bool       `json:"online"`
		LastSeenAt   *time.Time `json:"lastSeenAt,omitempty"`
		ReportedAt   *time.Time `json:"reportedAt,omitempty"`
		Generations  []int64    `json:"generations"`
	}
	out := make([]row, 0, len(rows))
	for _, d := range rows {
		gens := d.Generations
		if gens == nil {
			gens = []int64{}
		}
		out = append(out, row{d.ID, d.Name, d.Organization, string(d.State), d.Online, d.LastSeenAt, d.ReportedAt, gens})
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"counts": countsView(counts), "devices": out})
	return nil
}

// device says how to give one device's agent a key by hand.
func (a *API) device(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	d, err := devices.Lookup(r.Context(), a.db, httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	v, err := a.ring.Repin(r.Context(), id)
	if err != nil {
		return err
	}
	cmd := ""
	if v.Needed {
		cmd = trustKeyCommand(d.Platform, v)
	}
	unknown := v.Unknown
	if unknown == nil {
		unknown = []string{}
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{
		"state": string(v.State), "needed": v.Needed, "generation": v.Generation, "fingerprint": v.Fingerprint,
		"command": cmd, "force": v.Force, "unknownKeys": unknown, "reasons": v.Reasons,
		"platform": d.Platform, "online": d.Online, "canTerminal": d.CanTerminal, "siteId": d.SiteID,
	})
	return nil
}

// trustKeyCommand is the command that gives the agent the key, as it is run
// on that computer.
func trustKeyCommand(platform string, v jobkeys.RepinView) string {
	arg := strconv.FormatInt(v.Generation, 10) + ":" + v.Key
	if v.Force {
		arg += " --force"
	}
	if platform == "linux" {
		return "sudo easyrmm-agent trust-key " + arg
	}
	return `& "$env:ProgramFiles\EasyRMM\Agent\easyrmm-agent.exe" trust-key ` + arg
}
