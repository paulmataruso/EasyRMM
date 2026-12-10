package winutil

import (
	"bytes"
	_ "embed" // the runner
	"encoding/base64"
	"encoding/json"
	"fmt"
	"regexp"
	"slices"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// The runner's actions.
const (
	ActionApply = "apply"
	ActionUndo  = "undo"
	ActionCheck = "check"
)

// ResultPrefix starts the last line of the runner's output: the result, as one line of JSON.
const ResultPrefix = "EASYRMM-WINUTIL-RESULT-V1 "

//go:embed runner.ps1
var runnerScript string

// MaxItems bounds the keys of one request.
const MaxItems = 60

// regStep is one registry value of an item. The runner reads it for a check and writes it for an apply or an undo.
type regStep struct {
	Path string `json:"path"`
	Name string `json:"name"`
	Type string `json:"type"`
	// Want is the value the item sets; nil removes the value. Orig is what undo writes when HasOrig; nil removes it.
	Want    *string `json:"want"`
	Orig    *string `json:"orig"`
	HasOrig bool    `json:"hasOrig"`
}

type svcStep struct {
	Name string `json:"name"`
	Want string `json:"want"`
	Orig string `json:"orig"`
}

// stepScript is a script step of upstream's. PerUser says it reads or writes a user's own profile, so the runner runs it
// once for each user's profile, with HKCU: and the profile's folders pointing at that user.
type stepScript struct {
	Text    string `json:"text"`
	PerUser bool   `json:"perUser"`
}

type dnsDef struct {
	Primary    string `json:"primary,omitempty"`
	Secondary  string `json:"secondary,omitempty"`
	Primary6   string `json:"primary6,omitempty"`
	Secondary6 string `json:"secondary6,omitempty"`
	// Reset hands the servers back to DHCP.
	Reset bool `json:"reset,omitempty"`
}

// runDef is what the runner needs to know of an item.
type runDef struct {
	Key      string       `json:"key"`
	Kind     string       `json:"kind"`
	Registry []regStep    `json:"registry,omitempty"`
	Services []svcStep    `json:"services,omitempty"`
	Features []string     `json:"features,omitempty"`
	Appx     []string     `json:"appx,omitempty"`
	Invoke   []stepScript `json:"invoke,omitempty"`
	Undo     []stepScript `json:"undo,omitempty"`
	// Fix names one of the runner's own steps.
	Fix      string  `json:"fix,omitempty"`
	DNS      *dnsDef `json:"dns,omitempty"`
	Explorer bool    `json:"explorer,omitempty"`
}

// Selection names an item and, for a combo item, the setting.
type Selection struct {
	Key    string `json:"key"`
	Choice string `json:"choice,omitempty"`
	// Saved is what an earlier apply kept of the computer's own values, given back to an undo.
	Saved json.RawMessage `json:"-"`
}

// runItem is an item as the runner gets it.
type runItem struct {
	*runDef
	// Probe names the item and choice of a check of a combo item's setting.
	Probe  string          `json:"probe,omitempty"`
	Choice string          `json:"choice,omitempty"`
	Saved  json.RawMessage `json:"saved,omitempty"`
}

// Request is what the runner is given.
type Request struct {
	Action  string    `json:"action"`
	Catalog string    `json:"catalog"`
	Items   []runItem `json:"items"`
	// RestorePoint is the restore point step, run before the items of an apply.
	RestorePoint *runDef `json:"restorePoint,omitempty"`
}

var (
	choiceName = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9 _().-]{0,63}$`)
	itemKey    = regexp.MustCompile(`^[A-Za-z0-9_]{1,120}$`)
)

// defaultChoice is the setting undo returns a combo item to.
func (it *Item) defaultChoice() string {
	switch it.Kind {
	case KindDNS:
		return "Default"
	}
	if len(it.Choices) > 0 {
		return it.Choices[0].Name
	}
	return ""
}

// BuildRequest checks a selection against the catalog and builds the runner's request. The entries come from the catalog,
// never from the caller: a request carries keys.
func (c *Catalog) BuildRequest(action string, sel []Selection, restorePoint, server bool) (*Request, error) {
	f := apperr.Fields{}
	f.Check(slices.Contains([]string{ActionApply, ActionUndo, ActionCheck}, action), "action", "Choose apply, undo or check.")
	f.Check(len(sel) > 0, "items", "Choose at least one item.")
	f.Check(len(sel) <= MaxItems, "items", fmt.Sprintf("Choose at most %d items at once.", MaxItems))
	f.Check(!restorePoint || action == ActionApply, "restorePoint", "A restore point is made before an apply.")
	if err := f.Err(); err != nil {
		return nil, err
	}
	req := &Request{Action: action, Catalog: c.Upstream.Tag}
	seen := map[string]bool{}
	for _, s := range sel {
		if !itemKey.MatchString(s.Key) {
			return nil, apperr.Invalid("items", "An item's key is not valid.")
		}
		it, ok := c.byKey[s.Key]
		if !ok {
			return nil, apperr.Invalid("items", s.Key+" is not an item of the catalog.")
		}
		if seen[s.Key] {
			return nil, apperr.Invalid("items", it.Label+" is chosen twice.")
		}
		seen[s.Key] = true
		if server && !it.Servers && action != ActionCheck {
			return nil, apperr.Invalid("items", it.Label+" is not offered for a Windows Server: it changes what a client edition shows.")
		}
		if action == ActionUndo && !it.Reversible {
			return nil, apperr.Invalid("items", it.Label+" cannot be undone.")
		}
		if action == ActionCheck && !it.Checkable {
			return nil, apperr.Invalid("items", it.Label+" cannot be checked: it leaves nothing the computer can be asked about.")
		}
		items, err := it.runItems(action, s)
		if err != nil {
			return nil, err
		}
		req.Items = append(req.Items, items...)
	}
	if restorePoint {
		if c.restorePoint == nil {
			return nil, apperr.Invalid("restorePoint", "This catalog has no restore point step.")
		}
		req.RestorePoint = c.restorePoint
	}
	return req, nil
}

// runItems is the runner's items for one selection: usually one, for a check of a combo item one per setting.
func (it *Item) runItems(action string, s Selection) ([]runItem, error) {
	if it.choiceDefs == nil {
		return []runItem{{runDef: it.def, Saved: s.Saved}}, nil
	}
	if action == ActionCheck {
		var out []runItem
		for _, ch := range it.Choices {
			out = append(out, runItem{runDef: it.choiceDefs[ch.Name], Probe: it.Key + "#" + ch.Name, Choice: ch.Name})
		}
		return out, nil
	}
	choice := s.Choice
	if action == ActionUndo {
		choice = it.defaultChoice()
	}
	if !choiceName.MatchString(choice) {
		return nil, apperr.Invalid("items", it.Label+" needs one of its settings.")
	}
	d, ok := it.choiceDefs[choice]
	if !ok {
		return nil, apperr.Invalid("items", choice+" is not a setting of "+it.Label+".")
	}
	return []runItem{{runDef: d, Choice: choice, Saved: s.Saved}}, nil
}

// Script is the job's body for a request: the request as one base64 string, then the runner. The text of the entries is
// in the signed body and hashed with it, so what ran is what the audit record names.
func (r *Request) Script() (string, error) {
	b, err := json.Marshal(r)
	if err != nil {
		return "", err
	}
	var buf bytes.Buffer
	buf.WriteString("$EasyRmmRequest = '")
	buf.WriteString(base64.StdEncoding.EncodeToString(b))
	buf.WriteString("'\n")
	buf.WriteString(runnerScript)
	return buf.String(), nil
}

// Keys are the item keys of the request, without a probe's suffix.
func (r *Request) Keys() []string {
	var out []string
	for _, it := range r.Items {
		k := it.Key
		if !slices.Contains(out, k) {
			out = append(out, k)
		}
	}
	return out
}

// Label is the job's name in lists.
func (r *Request) Label(c *Catalog) string {
	verb := map[string]string{ActionApply: "Apply", ActionUndo: "Undo", ActionCheck: "Check"}[r.Action]
	keys := r.Keys()
	if len(keys) == 1 {
		if it, ok := c.byKey[keys[0]]; ok {
			return "WinUtil: " + strings.ToLower(verb) + " " + it.Label
		}
	}
	return fmt.Sprintf("WinUtil: %s %d items", strings.ToLower(verb), len(keys))
}
