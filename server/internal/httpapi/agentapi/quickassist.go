package agentapi

import (
	"context"
	"errors"
	"net/http"
	"net/netip"
	"strconv"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
	"github.com/paulmataruso/easyrmm/internal/qaticket"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/quickassist"
)

// QuickAssist is what the runner's requests need (ADR-0080).
type QuickAssist interface {
	Enroll(ctx context.Context, ip netip.Addr, req quickassist.EnrollRequest) (*quickassist.EnrollResult, error)
	StatusWait(ctx context.Context, device uuid.UUID, wait time.Duration) (*quickassist.RunnerState, error)
	SetMeshNode(ctx context.Context, device uuid.UUID, nodeID string, steps quickassist.MeshSteps) error
	SetEngineSteps(ctx context.Context, device uuid.UUID, steps quickassist.EngineSteps) error
	RunnerStream(w http.ResponseWriter, r *http.Request, device uuid.UUID) error
	FallbackToMesh(ctx context.Context, device uuid.UUID, reason string) error
	InstallConsent(ctx context.Context, device uuid.UUID, ip netip.Addr, accept bool) (*quickassist.Conversion, error)
	Converted(ctx context.Context, device uuid.UUID, ip netip.Addr) error
	RunnerEnd(ctx context.Context, device uuid.UUID, ip netip.Addr, reason string, rep *quickassist.Cleanup) error
	RunnerBranding(ctx context.Context) (quickassist.RunnerBranding, error)
	RunnerConfig(ctx context.Context) (quickassist.RunnerConfig, error)
	SubmitCode(ctx context.Context, device uuid.UUID, code string) error
}

// WithQuickAssist serves the Quick Assist runner's routes from q.
func (a *API) WithQuickAssist(q QuickAssist) *API {
	a.qa = q
	return a
}

func (a *API) registerQuickAssist(mux *http.ServeMux) {
	if a.qa == nil {
		return
	}
	mux.Handle("POST "+qaticket.PathEnroll, httpapi.Handle(a.qaEnroll))
	mux.Handle("POST "+qaticket.PathStatus, httpapi.Handle(a.signed(a.qaStatus)))
	mux.Handle("POST "+qaticket.PathBranding, httpapi.Handle(a.signed(a.qaBranding)))
	mux.Handle("POST "+qaticket.PathConfig, httpapi.Handle(a.qaConfig))
	mux.Handle("POST "+qaticket.PathSubmitCode, httpapi.Handle(a.signed(a.qaSubmitCode)))
	mux.Handle("POST "+qaticket.PathEnd, httpapi.Handle(a.signed(a.qaEnd)))
	mux.Handle("POST "+qaticket.PathMesh, httpapi.Handle(a.signed(a.qaMesh)))
	mux.Handle("POST "+qaticket.PathEngine, httpapi.Handle(a.signed(a.qaEngine)))
	mux.Handle("GET "+qadirect.PathRunner, httpapi.Handle(a.signedWith(1024, nil, a.qaDirect)))
	mux.Handle("POST "+qaticket.PathFallback, httpapi.Handle(a.signed(a.qaFallback)))
	mux.Handle("POST "+qaticket.PathInstall, httpapi.Handle(a.signed(a.qaInstall)))
	mux.Handle("POST "+qaticket.PathConverted, httpapi.Handle(a.signed(a.qaConverted)))
}

var (
	errQATicket = &httpapi.Error{Status: http.StatusUnauthorized, Code: "ticket_invalid", Message: "The ticket is not accepted. Ask for a new link."}
)

func mapQA(err error) error {
	switch {
	case errors.Is(err, quickassist.ErrTicket):
		return errQATicket
	case errors.Is(err, quickassist.ErrRateLimited):
		return errRateLimited
	}
	return err
}

func (a *API) qaEnroll(w http.ResponseWriter, r *http.Request) error {
	body, err := readBody(w, r, agentproto.MaxBody)
	if err != nil {
		return err
	}
	var in quickassist.EnrollRequest
	if err := decode(r, body, &in); err != nil {
		return err
	}
	out, err := a.qa.Enroll(r.Context(), httpapi.ClientIP(r), in)
	if err != nil {
		return mapQA(err)
	}
	httpapi.WriteJSON(w, http.StatusCreated, out)
	return nil
}

func (a *API) qaStatus(w http.ResponseWriter, r *http.Request, d *agents.Device, body []byte) error {
	var in struct {
		// WaitSeconds asks to hold the answer while the session waits for the
		// technician; the service bounds it.
		WaitSeconds int `json:"waitSeconds"`
	}
	if len(body) > 0 {
		if err := decode(r, body, &in); err != nil {
			return err
		}
	}
	wait := time.Duration(max(0, min(in.WaitSeconds, int(quickassist.MaxStatusWait/time.Second)))) * time.Second
	st, err := a.qa.StatusWait(r.Context(), d.ID, wait)
	if err != nil {
		return mapQA(err)
	}
	httpapi.WriteJSON(w, http.StatusOK, st)
	return nil
}

// qaBranding is the server-wide splash branding, for a runner that enrolled.
func (a *API) qaBranding(w http.ResponseWriter, r *http.Request, _ *agents.Device, _ []byte) error {
	b, err := a.qa.RunnerBranding(r.Context())
	if err != nil {
		return mapQA(err)
	}
	httpapi.WriteJSON(w, http.StatusOK, b)
	return nil
}

// qaConfig is the small session configuration a runner reads before consent
// (ADR-0145). It is unsigned: it holds nothing secret, like the landing page.
func (a *API) qaConfig(w http.ResponseWriter, r *http.Request) error {
	cfg, err := a.qa.RunnerConfig(r.Context())
	if err != nil {
		return mapQA(err)
	}
	httpapi.WriteJSON(w, http.StatusOK, cfg)
	return nil
}

// qaSubmitCode is the caller typing the code the technician read to them, in
// the tech-issued-code mode (ADR-0145). It is signed by the session's key.
func (a *API) qaSubmitCode(w http.ResponseWriter, r *http.Request, d *agents.Device, body []byte) error {
	var in struct {
		Code string `json:"code"`
	}
	if err := decode(r, body, &in); err != nil {
		return err
	}
	err := a.qa.SubmitCode(r.Context(), d.ID, in.Code)
	var wrong *quickassist.ErrWrongCode
	if errors.As(err, &wrong) {
		return &httpapi.Error{Status: http.StatusUnprocessableEntity, Code: "wrong_code",
			Message: "That is not the code your technician gave you. Tries left: " + strconv.Itoa(wrong.Left) + "."}
	}
	if err != nil {
		return mapQA(err)
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) qaEnd(w http.ResponseWriter, r *http.Request, d *agents.Device, body []byte) error {
	var in struct {
		Reason  string               `json:"reason"`
		Cleanup *quickassist.Cleanup `json:"cleanup"`
	}
	if err := decode(r, body, &in); err != nil {
		return err
	}
	if err := a.qa.RunnerEnd(r.Context(), d.ID, httpapi.ClientIP(r), in.Reason, in.Cleanup); err != nil {
		return mapQA(err)
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) qaInstall(w http.ResponseWriter, r *http.Request, d *agents.Device, body []byte) error {
	var in struct {
		Accept bool `json:"accept"`
	}
	if err := decode(r, body, &in); err != nil {
		return err
	}
	out, err := a.qa.InstallConsent(r.Context(), d.ID, httpapi.ClientIP(r), in.Accept)
	if err != nil {
		return mapQA(err)
	}
	if out == nil {
		out = &quickassist.Conversion{}
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) qaConverted(w http.ResponseWriter, r *http.Request, d *agents.Device, _ []byte) error {
	if err := a.qa.Converted(r.Context(), d.ID, httpapi.ClientIP(r)); err != nil {
		return mapQA(err)
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) qaMesh(w http.ResponseWriter, r *http.Request, d *agents.Device, body []byte) error {
	var in struct {
		NodeID string `json:"nodeId"`
		quickassist.MeshSteps
	}
	if err := decode(r, body, &in); err != nil {
		return err
	}
	if err := a.qa.SetMeshNode(r.Context(), d.ID, in.NodeID, in.MeshSteps); err != nil {
		return mapQA(err)
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) qaEngine(w http.ResponseWriter, r *http.Request, d *agents.Device, body []byte) error {
	var in quickassist.EngineSteps
	if err := decode(r, body, &in); err != nil {
		return err
	}
	if err := a.qa.SetEngineSteps(r.Context(), d.ID, in); err != nil {
		return mapQA(err)
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) qaFallback(w http.ResponseWriter, r *http.Request, d *agents.Device, body []byte) error {
	var in struct {
		Reason string `json:"reason"`
	}
	if err := decode(r, body, &in); err != nil {
		return err
	}
	if err := a.qa.FallbackToMesh(r.Context(), d.ID, in.Reason); err != nil {
		return mapQA(err)
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// qaDirect is the runner's end of the Direct engine's stream (ADR-0095): a
// signed upgrade, served for the device's own session only.
func (a *API) qaDirect(w http.ResponseWriter, r *http.Request, d *agents.Device, _ []byte) error {
	return mapQA(a.qa.RunnerStream(w, r, d.ID))
}
