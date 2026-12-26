package winmod

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"strings"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
)

// ParamOpID and ParamWindow are the parameters of an action that opens a change: the console's operation ID, and
// how long the host waits for the keep (seconds).
const (
	ParamOpID   = "opId"
	ParamWindow = "windowSeconds"
)

// ChangeSpec says an action opens a revertible change (device_changes) on the computer it runs on.
type ChangeSpec struct {
	// Module is the change's module (device_changes.module), registered with changes.RegisterModule.
	Module string
	// NeedPreview refuses the action unless a preview of the same specification ran on the computer within 15
	// minutes. The specification is the request's parameters without opId and windowSeconds.
	NeedPreview bool
	// RoundTrip changes are kept by the server once the agent has run the keep job.
	RoundTrip bool
	// Ignore names parameters left out of the specification: a typed confirmation that only the apply carries.
	Ignore []string
}

func (a Action) checkChange() error {
	if a.Change == nil {
		return nil
	}
	hasOpID := false
	for _, p := range a.Params {
		hasOpID = hasOpID || (p.Name == ParamOpID && p.Type == GUID && p.Required)
		if p.Name == ParamWindow && p.Type != Int {
			return errors.New("windowSeconds is a whole number")
		}
	}
	switch {
	case a.Change.Module == "":
		return errors.New("a change names its module")
	case !hasOpID:
		return errors.New("an action that opens a change declares a required opId parameter of type guid")
	case a.Operation != "" || a.Control != "":
		return errors.New("an action opens a change or an operation, not both")
	case !a.Changes && !a.Destructive && !a.Confirm:
		return errors.New("an action that opens a change changes the computer")
	}
	return nil
}

// ChangeSpecOf splits a request's canonical parameters into what the change is: its operation ID, its window (zero:
// the default), the specification (everything else but the ignored names, canonical) and the specification's SHA-256.
func ChangeSpecOf(params json.RawMessage, ignore ...string) (opID uuid.UUID, window int, spec json.RawMessage, sha string, err error) {
	m := map[string]any{}
	dec := json.NewDecoder(bytes.NewReader(params))
	dec.UseNumber()
	if err = dec.Decode(&m); err != nil {
		return
	}
	if s, _ := m[ParamOpID].(string); s != "" {
		if opID, err = uuid.Parse(s); err != nil {
			return
		}
	}
	if n, ok := m[ParamWindow].(json.Number); ok {
		w, e := n.Int64()
		if e != nil {
			err = e
			return
		}
		window = int(w)
	}
	delete(m, ParamOpID)
	delete(m, ParamWindow)
	for _, n := range ignore {
		delete(m, n)
	}
	// The server's own parameters (_action, _credentialKey, ...) are no part of what the person asked for.
	for k := range m {
		if strings.HasPrefix(k, "_") {
			delete(m, k)
		}
	}
	var raw []byte
	if raw, err = MarshalParams(m); err != nil {
		return
	}
	if spec, err = agentproto.CanonicalParams(raw); err != nil {
		return
	}
	sum := sha256.Sum256(spec)
	return opID, window, spec, hex.EncodeToString(sum[:]), nil
}

// PrepareRequest is one request of an action that has a Prepare, in the transaction that creates its job.
type PrepareRequest struct {
	Caller access.Caller
	Device OperationDevice
	Action Action
	// Job is the ID the job will have, for what is audited about it.
	Job uuid.UUID
	// Params are the validated parameters, canonical, without secrets and without server-only ones.
	Params map[string]any
}

// Prepared is what Prepare decided.
type Prepared struct {
	// Inject are server-only parameters (names start with an underscore) added before signing.
	Inject map[string]any
	// Secrets are values sealed apart, placed in the params at delivery only and never audited or kept, by
	// parameter name (a private key read for a restore).
	Secrets map[string]string
}
