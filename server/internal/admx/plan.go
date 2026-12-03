package admx

import (
	"fmt"
	"sort"
	"strconv"
	"strings"
)

// Op is one registry change of Microsoft's cmdlets: "set" (Set-GPRegistryValue with a value), "disable" (Set-GPRegistryValue
// -Disable, which writes the "delete this value on the client" marker; with no value name it deletes every value under the
// key), "remove" (Remove-GPRegistryValue of a value: back to Not Configured) or "removeKey" (Remove-GPRegistryValue of a
// key and what is under it, used for a list the setting owns).
type Op struct {
	Op        string `json:"op"`
	Key       string `json:"key"`
	ValueName string `json:"valueName,omitempty"`
	Type      string `json:"type,omitempty"`
	Value     string `json:"value,omitempty"`
}

// Choice is what the operator picked for a setting: its state and, for Enabled, the value of each element by its id.
type Choice struct {
	State  string         `json:"state"` // enabled, disabled, notConfigured
	Values map[string]any `json:"values,omitempty"`
}

// Scopes.
const (
	ScopeComputer = "computer"
	ScopeUser     = "user"
)

func hive(scope string) (string, error) {
	switch scope {
	case ScopeComputer:
		return `HKLM\`, nil
	case ScopeUser:
		return `HKCU\`, nil
	}
	return "", fmt.Errorf("scope must be computer or user")
}

// MaxListItems bounds a list element (a result and a parameter are limited).
const MaxListItems = 100

// Plan turns a choice for a setting into the registry operations that make it so. It follows the ADMX rules of Microsoft's
// documentation for enabledValue, disabledValue, the lists and each element type; nothing is written but by the cmdlets that
// run these operations.
func (p *Policy) Plan(scope string, ch Choice) ([]Op, error) {
	h, err := hive(scope)
	if err != nil {
		return nil, err
	}
	if (p.Class == "Machine" && scope != ScopeComputer) || (p.Class == "User" && scope != ScopeUser) {
		return nil, fmt.Errorf("this setting is a %s setting", strings.ToLower(p.Class))
	}
	var ops []Op
	add := func(o Op) {
		o.Key = h + o.Key
		for _, x := range ops {
			if x == o {
				return
			}
		}
		ops = append(ops, o)
	}
	setValue := func(key, name string, v Value) {
		switch v.Type {
		case "Delete":
			add(Op{Op: "disable", Key: key, ValueName: name})
		case "String":
			add(Op{Op: "set", Key: key, ValueName: name, Type: "String", Value: v.Str})
		case "QWord":
			add(Op{Op: "set", Key: key, ValueName: name, Type: "QWord", Value: strconv.FormatUint(v.Num, 10)})
		default:
			add(Op{Op: "set", Key: key, ValueName: name, Type: "DWord", Value: strconv.FormatUint(v.Num, 10)})
		}
	}
	setList := func(l []ListItem) {
		for _, it := range l {
			setValue(it.Key, it.ValueName, it.Value)
		}
	}
	switch ch.State {
	case "enabled":
		if p.ValueName != "" {
			v := Value{Type: "DWord", Num: 1}
			if p.EnabledValue != nil {
				v = *p.EnabledValue
			}
			setValue(p.Key, p.ValueName, v)
		}
		setList(p.EnabledList)
		for _, e := range p.Elements {
			if err := e.planEnabled(ch.Values[e.ID], setValue, func(o Op) { add(o) }); err != nil {
				return nil, fmt.Errorf("%s: %w", nonEmpty(e.Label, e.ID), err)
			}
		}
	case "disabled":
		switch {
		case p.DisabledValue != nil && p.ValueName != "":
			setValue(p.Key, p.ValueName, *p.DisabledValue)
		case p.ValueName != "":
			add(Op{Op: "disable", Key: p.Key, ValueName: p.ValueName})
		}
		setList(p.DisabledList)
		for _, e := range p.Elements {
			switch {
			case e.Type == "list":
				add(Op{Op: "disable", Key: e.Key})
			case e.ValueName != "":
				add(Op{Op: "disable", Key: e.Key, ValueName: e.ValueName})
			}
		}
	case "notConfigured":
		rm := func(key, name string) { add(Op{Op: "remove", Key: key, ValueName: name}) }
		if p.ValueName != "" {
			rm(p.Key, p.ValueName)
		}
		for _, it := range append(append([]ListItem{}, p.EnabledList...), p.DisabledList...) {
			rm(it.Key, it.ValueName)
		}
		for _, e := range p.Elements {
			switch e.Type {
			case "list":
				add(Op{Op: "removeKey", Key: e.Key})
			default:
				if e.ValueName != "" {
					rm(e.Key, e.ValueName)
				}
				for _, l := range [][]ListItem{e.TrueList, e.FalseList} {
					for _, it := range l {
						rm(it.Key, it.ValueName)
					}
				}
				for _, it := range e.Items {
					for _, li := range it.List {
						rm(li.Key, li.ValueName)
					}
				}
			}
		}
	default:
		return nil, fmt.Errorf("state must be enabled, disabled or notConfigured")
	}
	if len(ops) > 200 {
		return nil, fmt.Errorf("this change is %d registry operations; the limit is 200", len(ops))
	}
	return ops, nil
}

func nonEmpty(s, d string) string {
	if s != "" {
		return s
	}
	return d
}

func asUint(v any) (uint64, bool) {
	switch n := v.(type) {
	case float64:
		if n < 0 || n != float64(uint64(n)) {
			return 0, false
		}
		return uint64(n), true
	case int:
		if n < 0 {
			return 0, false
		}
		return uint64(n), true
	case int64:
		if n < 0 {
			return 0, false
		}
		return uint64(n), true
	case uint64:
		return n, true
	case string:
		u, err := strconv.ParseUint(strings.TrimSpace(n), 10, 64)
		return u, err == nil
	}
	return 0, false
}

func asStrings(v any) ([]string, bool) {
	switch s := v.(type) {
	case nil:
		return nil, true
	case []string:
		return s, true
	case []any:
		out := make([]string, 0, len(s))
		for _, x := range s {
			str, ok := x.(string)
			if !ok {
				return nil, false
			}
			out = append(out, str)
		}
		return out, true
	}
	return nil, false
}

func (e Element) planEnabled(v any, set func(key, name string, v Value), add func(Op)) error {
	if v == nil {
		v = e.Default
	}
	switch e.Type {
	case "decimal", "longDecimal":
		if v == nil {
			return fmt.Errorf("give a number")
		}
		n, ok := asUint(v)
		if !ok {
			return fmt.Errorf("give a whole number")
		}
		if e.Min != nil && n < *e.Min || e.Max != nil && n > *e.Max {
			return fmt.Errorf("the number must be from %d to %d", *e.Min, *e.Max)
		}
		switch {
		case e.StoreText:
			set(e.Key, e.ValueName, Value{Type: "String", Str: strconv.FormatUint(n, 10)})
		case e.Type == "longDecimal":
			set(e.Key, e.ValueName, Value{Type: "QWord", Num: n})
		default:
			set(e.Key, e.ValueName, Value{Type: "DWord", Num: n})
		}
	case "text":
		s, _ := v.(string)
		if v != nil {
			if _, ok := v.(string); !ok {
				return fmt.Errorf("give text")
			}
		}
		if e.Required && s == "" {
			return fmt.Errorf("this value is required")
		}
		if e.MaxLength > 0 && len([]rune(s)) > e.MaxLength {
			return fmt.Errorf("at most %d characters", e.MaxLength)
		}
		if strings.ContainsAny(s, "\x00") {
			return fmt.Errorf("text cannot hold a null character")
		}
		if e.Expandable {
			add(Op{Op: "set", Key: e.Key, ValueName: e.ValueName, Type: "ExpandString", Value: s})
		} else {
			set(e.Key, e.ValueName, Value{Type: "String", Str: s})
		}
	case "boolean":
		b, ok := v.(bool)
		if v == nil {
			b, ok = false, true
		}
		if !ok {
			return fmt.Errorf("give true or false")
		}
		tv, fv := e.TrueValue, e.FalseValue
		if tv == nil && len(e.TrueList) == 0 {
			tv = &Value{Type: "DWord", Num: 1}
		}
		if fv == nil && len(e.FalseList) == 0 {
			fv = &Value{Type: "DWord", Num: 0}
		}
		pick, list := tv, e.TrueList
		if !b {
			pick, list = fv, e.FalseList
		}
		if pick != nil && e.ValueName != "" {
			set(e.Key, e.ValueName, *pick)
		}
		for _, it := range list {
			set(it.Key, it.ValueName, it.Value)
		}
	case "enum":
		i, ok := asUint(v)
		if v == nil {
			i, ok = 0, true
		}
		if !ok || i >= uint64(len(e.Items)) {
			return fmt.Errorf("pick one of the %d choices", len(e.Items))
		}
		it := e.Items[i]
		if e.ValueName != "" {
			set(e.Key, e.ValueName, it.Value)
		}
		for _, li := range it.List {
			set(li.Key, li.ValueName, li.Value)
		}
	case "list":
		items, ok := asStrings(v)
		if !ok {
			return fmt.Errorf("give a list of text")
		}
		if len(items) > MaxListItems {
			return fmt.Errorf("at most %d items", MaxListItems)
		}
		if e.Required && len(items) == 0 {
			return fmt.Errorf("this list needs an item")
		}
		if !e.Additive {
			add(Op{Op: "removeKey", Key: e.Key})
		}
		typ := "String"
		if e.Expandable {
			typ = "ExpandString"
		}
		for i, s := range items {
			name, val := e.Prefix+strconv.Itoa(i+1), s
			if e.Explicit {
				n, v2, found := strings.Cut(s, "=")
				if !found || n == "" {
					return fmt.Errorf("each item is a name, an equals sign and a value")
				}
				name, val = n, v2
			}
			if strings.ContainsAny(name+val, "\x00") {
				return fmt.Errorf("an item cannot hold a null character")
			}
			add(Op{Op: "set", Key: e.Key, ValueName: name, Type: typ, Value: val})
		}
	case "multiText":
		items, ok := asStrings(v)
		if !ok {
			if s, isStr := v.(string); isStr {
				items, ok = strings.Split(strings.ReplaceAll(s, "\r\n", "\n"), "\n"), true
			}
		}
		if !ok {
			return fmt.Errorf("give lines of text")
		}
		var keep []string
		for _, s := range items {
			if s == "" {
				continue
			}
			if strings.ContainsAny(s, "|\x00") {
				return fmt.Errorf("a line cannot hold | or a null character")
			}
			keep = append(keep, s)
		}
		if e.Required && len(keep) == 0 {
			return fmt.Errorf("this value is required")
		}
		add(Op{Op: "set", Key: e.Key, ValueName: e.ValueName, Type: "MultiString", Value: strings.Join(keep, MultiSep)})
	default:
		return fmt.Errorf("an element of type %q cannot be edited", e.Type)
	}
	return nil
}

// MultiSep joins a multi-string value's items (the registry actions' form).
const MultiSep = "|"

// State is what a GPO's Registry.pol says of a setting.
type State struct {
	State  string         `json:"state"` // enabled, disabled, notConfigured
	Values map[string]any `json:"values,omitempty"`
}

type polIndex map[string]PolEntry

func pk(key, name string) string {
	return strings.ToLower(strings.TrimRight(key, `\`)) + "\x00" + strings.ToLower(name)
}

func indexPol(entries []PolEntry) polIndex {
	m := polIndex{}
	for _, e := range entries {
		m[pk(e.Key, e.Value)] = e
	}
	return m
}

func (ix polIndex) deleted(key, name string) bool {
	_, ok := ix[pk(key, delPrefix+name)]
	return ok
}

func entryIs(e PolEntry, v Value) bool {
	switch v.Type {
	case "DWord":
		return e.Type == RegDWord && e.Text() == strconv.FormatUint(v.Num, 10)
	case "QWord":
		return e.Type == RegQWord && e.Text() == strconv.FormatUint(v.Num, 10)
	case "String":
		return (e.Type == RegSZ || e.Type == RegExpandSZ) && e.Text() == v.Str
	}
	return false
}

// StateOf reads a setting's state and the values of its elements from the entries of the right hive's Registry.pol.
func (p *Policy) StateOf(entries []PolEntry) State {
	ix := indexPol(entries)
	st := State{State: "notConfigured"}
	present := func(key, name string) (PolEntry, bool) {
		e, ok := ix[pk(key, name)]
		return e, ok
	}
	listMatches := func(l []ListItem) bool {
		if len(l) == 0 {
			return false
		}
		for _, it := range l {
			e, ok := present(it.Key, it.ValueName)
			if !ok && it.Value.Type == "Delete" {
				if !ix.deleted(it.Key, it.ValueName) {
					return false
				}
				continue
			}
			if !ok || !entryIs(e, it.Value) {
				return false
			}
		}
		return true
	}
	switch {
	case p.ValueName != "":
		e, ok := present(p.Key, p.ValueName)
		ev := Value{Type: "DWord", Num: 1}
		if p.EnabledValue != nil {
			ev = *p.EnabledValue
		}
		switch {
		case ok && ev.Type != "Delete" && entryIs(e, ev):
			st.State = "enabled"
		case ok && p.DisabledValue != nil && entryIs(e, *p.DisabledValue):
			st.State = "disabled"
		case !ok && ix.deleted(p.Key, p.ValueName):
			st.State = "disabled"
		case ok && p.EnabledValue == nil && p.DisabledValue == nil && len(p.Elements) == 0:
			st.State = "enabled"
		}
	case listMatches(p.EnabledList):
		st.State = "enabled"
	case listMatches(p.DisabledList):
		st.State = "disabled"
	}
	if st.State == "notConfigured" && p.ValueName == "" {
		anyVal, anyDel := false, false
		for _, e := range p.Elements {
			if e.Type == "list" {
				if len(listEntries(entries, e.Key)) > 0 {
					anyVal = true
				}
				if _, ok := present(e.Key, delVals); ok {
					anyDel = true
				}
				continue
			}
			if e.ValueName == "" {
				continue
			}
			if _, ok := present(e.Key, e.ValueName); ok {
				anyVal = true
			} else if ix.deleted(e.Key, e.ValueName) {
				anyDel = true
			}
		}
		switch {
		case anyVal:
			st.State = "enabled"
		case anyDel:
			st.State = "disabled"
		}
	}
	if st.State == "enabled" {
		st.Values = map[string]any{}
		for _, e := range p.Elements {
			if v, ok := e.valueFrom(entries, ix); ok {
				st.Values[e.ID] = v
			}
		}
	}
	return st
}

// listEntries are the non-marker entries directly under a key, in the order of their names.
func listEntries(entries []PolEntry, key string) []PolEntry {
	var out []PolEntry
	for _, e := range entries {
		if strings.EqualFold(strings.TrimRight(e.Key, `\`), strings.TrimRight(key, `\`)) {
			if _, marker := IsDeleteMarker(e.Value); marker || strings.HasPrefix(e.Value, "**") {
				continue
			}
			out = append(out, e)
		}
	}
	sort.SliceStable(out, func(i, j int) bool {
		a, ea := strconv.Atoi(out[i].Value)
		b, eb := strconv.Atoi(out[j].Value)
		if ea == nil && eb == nil {
			return a < b
		}
		return out[i].Value < out[j].Value
	})
	return out
}

func (e Element) valueFrom(entries []PolEntry, ix polIndex) (any, bool) {
	get := func() (PolEntry, bool) { en, ok := ix[pk(e.Key, e.ValueName)]; return en, ok && e.ValueName != "" }
	switch e.Type {
	case "decimal", "longDecimal":
		en, ok := get()
		if !ok {
			return nil, false
		}
		n, err := strconv.ParseUint(en.Text(), 10, 64)
		return n, err == nil
	case "text":
		en, ok := get()
		if !ok {
			return nil, false
		}
		return en.Text(), true
	case "multiText":
		en, ok := get()
		if !ok {
			return nil, false
		}
		if t := en.Text(); t != "" {
			return strings.Split(t, MultiSep), true
		}
		return []string{}, true
	case "boolean":
		en, ok := get()
		if !ok {
			return nil, false
		}
		tv := Value{Type: "DWord", Num: 1}
		if e.TrueValue != nil {
			tv = *e.TrueValue
		}
		return entryIs(en, tv), true
	case "enum":
		en, ok := get()
		if !ok {
			return nil, false
		}
		for i, it := range e.Items {
			if entryIs(en, it.Value) {
				return i, true
			}
		}
		return nil, false
	case "list":
		var out []string
		for _, en := range listEntries(entries, e.Key) {
			if e.Explicit {
				out = append(out, en.Value+"="+en.Text())
			} else {
				out = append(out, en.Text())
			}
		}
		return out, len(out) > 0
	}
	return nil, false
}
