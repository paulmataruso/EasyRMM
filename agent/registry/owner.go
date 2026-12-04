package registry

import (
	"encoding/json"
	"slices"
	"strings"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/registryrules"
	"github.com/paulmataruso/easyrmm/internal/winpolicy"
)

// The warnings of a prepare (ADR-0067, Writes): who else sets the value, from
// ADR-0054's one ownership reader, and whether Windows hardening's manifest
// lists it. Neither stops a change; the console shows them before it is
// confirmed.

// maxOwnerValues bounds how many values of a subtree the reader is asked
// about (its request holds at most 1000).
const maxOwnerValues = 200

// OwnerValue is a value the reader is asked about: a path under HKLM and a
// name.
type OwnerValue struct {
	Path, Name string
}

// OwnerAnswer is the reader's answer for one value.
type OwnerAnswer struct {
	Result  string   `json:"result"`
	Owner   string   `json:"owner"`
	Policy  string   `json:"policy"`
	Reasons []string `json:"reasons"`
}

// OwnerReader asks the reader about values, one answer each in order. note
// says why it could not answer (it was not there, could not run or took too
// long), with nil answers.
type OwnerReader func(values []OwnerValue) (answers []OwnerAnswer, note string)

// ownerDeadlineSeconds is the time the reader gives its slowest read: it
// answers, with what it could not read said, before the agent's own timeout
// (a domain member's gpresult takes 25 seconds on a cold start).
const ownerDeadlineSeconds = 15

type ownerRequestValue struct {
	Path     string `json:"path"`
	Name     string `json:"name"`
	Defender bool   `json:"defender,omitempty"`
}

// ownerRequest is the reader's request file for the values, with its deadline.
func ownerRequest(values []OwnerValue) ([]byte, error) {
	req := struct {
		Registry        []ownerRequestValue `json:"registry"`
		DeadlineSeconds int                 `json:"deadlineSeconds"`
	}{DeadlineSeconds: ownerDeadlineSeconds}
	for _, v := range values {
		req.Registry = append(req.Registry, ownerRequestValue{Path: v.Path, Name: v.Name,
			Defender: strings.Contains(strings.ToLower(v.Path), "windows defender")})
	}
	return json.Marshal(req)
}

type ownerRef struct {
	rel  []string
	name string
}

// hklmPath is the HKLM path of a key as the reader wants it, from its
// kernel's name; "" for a key outside HKLM.
func hklmPath(kernel string) string {
	h, names, err := registryrules.ParseText(kernel)
	if err != nil || h != registryrules.HKLM {
		return ""
	}
	return "HKLM\\" + strings.Join(names, "\\")
}

// typedHKLM is the HKLM path of a key that is not there, from what was
// typed: only for the 64-bit view, where the typed path is the physical one.
func (e *engine) typedHKLM() string {
	if registryrules.Hive(e.in.Hive) != registryrules.HKLM || e.view != registryrules.View64 {
		return ""
	}
	return "HKLM\\" + strings.Join(e.in.Path, "\\")
}

// warn fills a prepare's owner and hardening warnings. base is the key's HKLM
// path ("" when it is not under HKLM: no warning), values the values the
// reader is asked about, and name the one value a value prepare is about.
func (e *engine) warn(p *agentproto.RegPrep, base string, values []OwnerValue, name *string) {
	if base == "" || e.in.SkipWarnings {
		return
	}
	if len(values) > 0 {
		var answers []OwnerAnswer
		var note string
		if e.o.Owners == nil {
			note = "The ownership reader is not available on this agent."
		} else {
			answers, note = e.o.Owners(values)
		}
		p.Owner = summarizeOwners(answers, note, len(values))
	}
	if e.o.Manifest != nil {
		if raw, err := e.o.Manifest(); err == nil {
			p.Hardening = HardeningModule(raw, base, name)
		}
	}
}

// summarizeOwners reduces the answers to the worst: an owner, else cannot
// tell, else none.
func summarizeOwners(a []OwnerAnswer, note string, asked int) *agentproto.RegOwner {
	o := &agentproto.RegOwner{Asked: asked}
	if len(a) != asked {
		o.Result, o.Note = winpolicy.ResultCannotTell, note
		if o.Note == "" {
			o.Note = "The reader gave no answer."
		}
		return o
	}
	o.Result = winpolicy.ResultNone
	for _, x := range a {
		switch x.Result {
		case winpolicy.ResultOwner:
			o.Owned++
			if o.Result != winpolicy.ResultOwner {
				o.Result, o.Owner, o.Policy = winpolicy.ResultOwner, x.Owner, x.Policy
			}
		case winpolicy.ResultCannotTell:
			if o.Result == winpolicy.ResultNone {
				o.Result = winpolicy.ResultCannotTell
			}
			for _, r := range x.Reasons {
				if !slices.Contains(o.Reasons, r) && len(o.Reasons) < 8 {
					o.Reasons = append(o.Reasons, r)
				}
			}
		}
	}
	return o
}

// HardeningModule finds the modules of Windows hardening's manifest that list
// a registry value (name set) or any value under a key (name nil), or "". The
// manifest is {"modules": {name: {"settings": {id: {"store": "registry",
// "path": "HKLM\...", "name": "..."}}}}}.
func HardeningModule(manifest []byte, base string, name *string) string {
	var m struct {
		Modules map[string]struct {
			Settings map[string]struct {
				Store string `json:"store"`
				Path  string `json:"path"`
				Name  string `json:"name"`
			} `json:"settings"`
		} `json:"modules"`
	}
	if json.Unmarshal(manifest, &m) != nil {
		return ""
	}
	norm := func(s string) string {
		s = strings.ReplaceAll(strings.ToUpper(s), "/", "\\")
		s = strings.TrimPrefix(s, "HKLM:")
		s = strings.TrimPrefix(s, "HKLM")
		return strings.Trim(s, "\\")
	}
	want := norm(base)
	var found []string
	for mod, v := range m.Modules {
		for _, s := range v.Settings {
			if s.Store != "registry" {
				continue
			}
			path := norm(s.Path)
			var hit bool
			if name != nil {
				hit = path == want && strings.EqualFold(s.Name, *name)
			} else {
				hit = path == want || strings.HasPrefix(path, want+"\\")
			}
			if hit {
				found = append(found, mod)
				break
			}
		}
	}
	slices.Sort(found)
	return strings.Join(found, ", ")
}
