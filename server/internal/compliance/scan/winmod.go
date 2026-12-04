package scan

import (
	"encoding/json"
	"fmt"
	"strconv"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/compliance"
)

// The winmod executor (ADR-0078, section 4, and C4's "not built here"). A control with executor "winmod" reads the
// typed result of a Windows module's read action, as the module itself stores it, and judges one fact in it. The
// scan reads the result the module's own schedule last stored, for the controller chosen for the domain
// (ADR-0075, section 3); it starts no job of its own, so a scan of a domain is as old as the module's last read, and
// the result's own time says so.

// WinmodControl is what the scan needs of a winmod control.
type WinmodControl struct {
	ID      string
	Version int
	Ref     compliance.WinmodRef
}

// WinmodResult is a winmod control's result on one computer, before it is stored.
type WinmodResult struct {
	ControlID      string
	ControlVersion int
	State          string
	Observed       json.RawMessage
	Expected       json.RawMessage
}

// EvalWinmod judges a control against the stored result of its action. A result that does not hold the fact is
// unknown, never in place.
func EvalWinmod(c WinmodControl, data []byte) WinmodResult {
	r := WinmodResult{ControlID: c.ID, ControlVersion: c.Version, State: compliance.StateUnknown}
	r.Expected = raw(map[string]any{"op": c.Ref.Op, "want": c.Ref.Want, "path": c.Ref.Path})
	var doc any
	if err := json.Unmarshal(data, &doc); err != nil {
		return r
	}
	v, ok := lookup(doc, c.Ref.Path)
	if !ok {
		return r
	}
	r.Observed = raw(map[string]any{"value": v})
	switch c.Ref.Op {
	case compliance.OpEq:
		if equalValue(v, c.Ref.Want) {
			r.State = compliance.StateInPlace
		} else {
			r.State = compliance.StateNotInPlace
		}
	case compliance.OpLte, compliance.OpGte:
		have, ok1 := number(v)
		want, ok2 := number(c.Ref.Want)
		if !ok1 || !ok2 {
			return r
		}
		if (c.Ref.Op == compliance.OpLte && have <= want) || (c.Ref.Op == compliance.OpGte && have >= want) {
			r.State = compliance.StateInPlace
		} else {
			r.State = compliance.StateNotInPlace
		}
	case compliance.OpCheckOK:
		// A module's own finding: ok and not_applicable are in place, warning is partly, critical is not in place; a
		// finding that could not run, or one of another word, is unknown.
		switch s, _ := v.(string); s {
		case "ok", "not_applicable":
			r.State = compliance.StateInPlace
		case "warning":
			r.State = compliance.StatePartly
		case "critical":
			r.State = compliance.StateNotInPlace
		}
	}
	return r
}

// lookup follows a path of names through objects, and of name[key=value] through a list, taking the first element
// whose key has that value. It says whether the path led to a value.
func lookup(doc any, path string) (any, bool) {
	cur := doc
	for _, seg := range strings.Split(path, ".") {
		name, filter, hasFilter := strings.Cut(seg, "[")
		obj, ok := cur.(map[string]any)
		if !ok {
			return nil, false
		}
		if cur, ok = obj[name]; !ok {
			return nil, false
		}
		if !hasFilter {
			continue
		}
		key, val, ok := strings.Cut(strings.TrimSuffix(filter, "]"), "=")
		list, isList := cur.([]any)
		if !ok || !isList {
			return nil, false
		}
		found := false
		for _, e := range list {
			if m, isMap := e.(map[string]any); isMap && fmt.Sprint(m[key]) == val {
				cur, found = m, true
				break
			}
		}
		if !found {
			return nil, false
		}
	}
	return cur, cur != nil
}

func number(v any) (float64, bool) {
	switch x := v.(type) {
	case float64:
		return x, true
	case int:
		return float64(x), true
	case int64:
		return float64(x), true
	case string:
		f, err := strconv.ParseFloat(x, 64)
		return f, err == nil
	}
	return 0, false
}

func equalValue(a, b any) bool {
	if fa, ok := number(a); ok {
		if fb, ok := number(b); ok {
			return fa == fb
		}
	}
	return fmt.Sprint(a) == fmt.Sprint(b)
}

// WinmodActions lists the distinct actions the controls read, in order.
func WinmodActions(cs []WinmodControl) []string {
	var out []string
	for _, c := range cs {
		a := c.Ref.Module + "." + c.Ref.Action
		found := false
		for _, o := range out {
			found = found || o == a
		}
		if !found {
			out = append(out, a)
		}
	}
	return out
}
