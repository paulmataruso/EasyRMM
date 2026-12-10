package office

import (
	"encoding/base64"
	"encoding/json"
	"strconv"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// ScriptInput is the one JSON value the device script receives as its
// argument (ADR-0105 D2). The server owns every table and sends only resolved
// values: product IDs as the ODT writes them (EEA forms swapped in), a
// channel and edition, languages and ExcludeApp IDs from the allow-lists.
// The script validates each again; nothing the operator typed becomes script
// text. It carries no secret (D7).
type ScriptInput struct {
	Action    Action    `json:"action"`
	Family    Family    `json:"family,omitempty"`
	Licensing Licensing `json:"licensing,omitempty"`
	// Products are ODT product IDs.
	Products    []string `json:"products,omitempty"`
	Channel     string   `json:"channel,omitempty"`
	Version     string   `json:"version,omitempty"`
	Edition     string   `json:"edition,omitempty"`
	Languages   []string `json:"languages,omitempty"`
	ExcludeApps []string `json:"excludeApps,omitempty"`
	// RemoveMSI is `<RemoveMSI/>`, RemoveC2R is `<Remove All="TRUE"/>`
	// (the two real ODT operations behind removeOld).
	RemoveMSI  bool           `json:"removeMsi,omitempty"`
	RemoveC2R  bool           `json:"removeC2r,omitempty"`
	CloseApps  bool           `json:"closeApps,omitempty"`
	Shared     bool           `json:"shared,omitempty"`
	Activation ScriptActivate `json:"activation"`
	AcceptEULA bool           `json:"acceptEula,omitempty"`
	// OdtSource is "uploaded" to skip Microsoft's download of the Office
	// Deployment Tool and use the operator's upload.
	OdtSource string `json:"odtSource,omitempty"`
	// TimeoutSeconds is the job's time limit; the script ends its own wait
	// ten minutes before it (exit 5).
	TimeoutSeconds int `json:"timeoutSeconds,omitempty"`
	// Payload is the server's copy of the Office files (Source easyrmm). The
	// agent stages it and writes SourcePath, the local folder the Office
	// Deployment Tool installs from; the script never sees a server address.
	Payload    *agentproto.OfficePayload `json:"payload,omitempty"`
	SourcePath string                    `json:"sourcePath,omitempty"`
}

// ScriptActivate is the activation part of ScriptInput.
type ScriptActivate struct {
	Mode    string `json:"mode,omitempty"`
	KMSHost string `json:"kmsHost,omitempty"`
	KMSPort int    `json:"kmsPort,omitempty"`
}

// ScriptInput turns a validated request into the script's input.
func (r *Resolved) ScriptInput() ScriptInput {
	p := r.RemoveOld.Plan()
	return ScriptInput{
		Action: r.Action, Family: r.Family, Licensing: r.Licensing, Products: r.ODTProducts,
		Channel: r.Channel, Version: r.Version, Edition: r.Edition, Languages: r.Languages, ExcludeApps: r.ExcludeApps,
		RemoveMSI: p.RemoveMSI, RemoveC2R: p.RemoveAllC2R, CloseApps: r.CloseApps, Shared: r.Shared, AcceptEULA: r.AcceptEULA, OdtSource: r.ODTSource,
		Activation: ScriptActivate{Mode: r.Activation.Mode, KMSHost: r.Activation.KMSHost, KMSPort: r.Activation.KMSPort},
	}
}

// ScriptArg is the input as the script's single argument: the JSON as base64
// of its UTF-8 bytes, so no shell quoting can touch it (the script also
// reads plain JSON). timeoutSeconds is the job's limit, or 0 when unknown.
func (r *Resolved) ScriptArg(timeoutSeconds int) (string, error) {
	in := r.ScriptInput()
	in.TimeoutSeconds = timeoutSeconds
	if r.Payload != nil {
		in.Payload = r.Payload
		in.Version = r.Payload.Build // the staged build is the one to install
	}
	b, err := json.Marshal(in)
	return base64.StdEncoding.EncodeToString(b), err
}

// PackageName is what the job's Package field holds: the first product ID the
// operator chose, or "Office" for an action on what is installed.
func (r *Resolved) PackageName() string {
	if len(r.Products) > 0 {
		return r.Products[0]
	}
	return "Office"
}

// Label names the action for job lists: "Install Office LTSC Professional
// Plus 2024 (64-bit)".
func (r *Resolved) Label() string {
	verb := map[Action]string{ActionInstall: "Install", ActionUpdate: "Update", ActionUninstall: "Uninstall",
		ActionRepair: "Repair", ActionChangeChannel: "Change the channel of"}[r.Action]
	what := "Office"
	if len(r.Products) > 0 {
		if p, ok := ProductByID(r.Products[0]); ok {
			what = p.Name
		}
		if n := len(r.Products) - 1; n == 1 {
			what += " and 1 more product"
		} else if n > 1 {
			what += " and " + strconv.Itoa(n) + " more products"
		}
	}
	s := verb + " " + what
	if r.Action == ActionInstall || r.Action == ActionChangeChannel {
		if r.Edition == "32" {
			s += " (32-bit)"
		} else {
			s += " (64-bit)"
		}
	}
	return s
}
