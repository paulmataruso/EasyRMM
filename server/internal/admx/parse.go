// Package admx reads Group Policy administrative templates (ADMX files and their ADML language files, as the
// Group Policy Management Editor does) into a catalogue of settings, turns a choice for a setting into the registry
// values that set it, reads a Registry.pol file to say what a GPO has configured, and searches the catalogue (ADR-0083,
// section 3). It reads files and writes none: EasyRMM only ever changes a GPO through Microsoft's cmdlets.
package admx

import (
	"bytes"
	"encoding/xml"
	"fmt"
	"io"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

// Value is a registry value an ADMX names: a number (DWord or QWord), a string, or "delete" (remove the value).
type Value struct {
	Type string `json:"type"` // DWord, QWord, String, Delete
	Num  uint64 `json:"num,omitempty"`
	Str  string `json:"str,omitempty"`
}

// ListItem is one registry value of an enabledList, disabledList, trueList, falseList or an enum item's valueList.
type ListItem struct {
	Key       string `json:"key"`
	ValueName string `json:"valueName"`
	Value     Value  `json:"value"`
}

// EnumItem is one choice of a drop-down list.
type EnumItem struct {
	Display string     `json:"display"`
	Value   Value      `json:"value"`
	List    []ListItem `json:"list,omitempty"`
}

// Element is one control of a setting: a number, a text box, a check box, a drop-down list, a list or a multi-line
// text box.
type Element struct {
	ID         string     `json:"id"`
	Type       string     `json:"type"` // decimal, longDecimal, text, boolean, enum, list, multiText
	Key        string     `json:"key,omitempty"`
	ValueName  string     `json:"valueName,omitempty"`
	Label      string     `json:"label,omitempty"`
	Required   bool       `json:"required,omitempty"`
	Min        *uint64    `json:"min,omitempty"`
	Max        *uint64    `json:"max,omitempty"`
	MaxLength  int        `json:"maxLength,omitempty"`
	StoreText  bool       `json:"storeAsText,omitempty"`
	Expandable bool       `json:"expandable,omitempty"`
	Additive   bool       `json:"additive,omitempty"`
	Explicit   bool       `json:"explicitValue,omitempty"`
	Prefix     string     `json:"valuePrefix,omitempty"`
	Items      []EnumItem `json:"items,omitempty"`
	TrueValue  *Value     `json:"trueValue,omitempty"`
	FalseValue *Value     `json:"falseValue,omitempty"`
	TrueList   []ListItem `json:"trueList,omitempty"`
	FalseList  []ListItem `json:"falseList,omitempty"`
	// Default is the presentation's default: a number, text, true or false, or an enum item's index.
	Default any `json:"default,omitempty"`
}

// Policy is one setting of the Group Policy editor.
type Policy struct {
	ID            string     `json:"id"` // namespace:name
	Name          string     `json:"name"`
	Class         string     `json:"class"` // Machine, User or Both
	Display       string     `json:"display"`
	Explain       string     `json:"explain,omitempty"`
	Category      string     `json:"category"` // category ID
	SupportedOn   string     `json:"supportedOn,omitempty"`
	Key           string     `json:"key"`
	ValueName     string     `json:"valueName,omitempty"`
	EnabledValue  *Value     `json:"enabledValue,omitempty"`
	DisabledValue *Value     `json:"disabledValue,omitempty"`
	EnabledList   []ListItem `json:"enabledList,omitempty"`
	DisabledList  []ListItem `json:"disabledList,omitempty"`
	Elements      []Element  `json:"elements,omitempty"`
	File          string     `json:"file"`
	lower         string
}

// Category is a node of the template tree.
type Category struct {
	ID       string   `json:"id"`
	Display  string   `json:"display"`
	Explain  string   `json:"explain,omitempty"`
	Parent   string   `json:"parent,omitempty"`
	Children []string `json:"children,omitempty"`
}

// Catalogue is every setting of a set of templates in one language.
type Catalogue struct {
	Lang       string               `json:"lang"`
	Hash       string               `json:"hash"`
	Categories map[string]*Category `json:"categories"`
	Policies   []*Policy            `json:"policies"`
	byID       map[string]*Policy   `json:"-"`
	Roots      []string             `json:"roots"`
	Problems   []string             `json:"problems,omitempty"`
	support    map[string]string    `json:"-"`
	byCat      map[string][]*Policy `json:"-"`
	index      map[string]*Policy   `json:"-"`
}

// Policy returns the setting with the given identifier.
func (c *Catalogue) Policy(id string) (*Policy, bool) { p, ok := c.byID[id]; return p, ok }

// In returns the settings directly in a category, in display order.
func (c *Catalogue) In(cat string) []*Policy { return c.byCat[cat] }

// XML shapes ------------------------------------------------------------------------------------------------------

type xValue struct {
	Decimal *struct {
		Value string `xml:"value,attr"`
	} `xml:"decimal"`
	LongDecimal *struct {
		Value string `xml:"value,attr"`
	} `xml:"longDecimal"`
	String *string   `xml:"string"`
	Delete *struct{} `xml:"delete"`
}

type xListItem struct {
	Key       string `xml:"key,attr"`
	ValueName string `xml:"valueName,attr"`
	Value     xValue `xml:"value"`
}

type xList struct {
	DefaultKey string      `xml:"defaultKey,attr"`
	Items      []xListItem `xml:"item"`
}

type xEnumItem struct {
	DisplayName string `xml:"displayName,attr"`
	Value       xValue `xml:"value"`
	ValueList   *xList `xml:"valueList"`
}

type xElement struct {
	XMLName    xml.Name
	ID         string      `xml:"id,attr"`
	Key        string      `xml:"key,attr"`
	ValueName  string      `xml:"valueName,attr"`
	Required   string      `xml:"required,attr"`
	MinValue   string      `xml:"minValue,attr"`
	MaxValue   string      `xml:"maxValue,attr"`
	MaxLength  string      `xml:"maxLength,attr"`
	StoreText  string      `xml:"storeAsText,attr"`
	Expandable string      `xml:"expandable,attr"`
	Additive   string      `xml:"additive,attr"`
	Explicit   string      `xml:"explicitValue,attr"`
	Prefix     string      `xml:"valuePrefix,attr"`
	Items      []xEnumItem `xml:"item"`
	TrueValue  *xValue     `xml:"trueValue"`
	FalseValue *xValue     `xml:"falseValue"`
	TrueList   *xList      `xml:"trueList"`
	FalseList  *xList      `xml:"falseList"`
}

type xPolicy struct {
	Name         string `xml:"name,attr"`
	Class        string `xml:"class,attr"`
	DisplayName  string `xml:"displayName,attr"`
	ExplainText  string `xml:"explainText,attr"`
	Presentation string `xml:"presentation,attr"`
	Key          string `xml:"key,attr"`
	ValueName    string `xml:"valueName,attr"`
	Parent       *struct {
		Ref string `xml:"ref,attr"`
	} `xml:"parentCategory"`
	SupportedOn *struct {
		Ref string `xml:"ref,attr"`
	} `xml:"supportedOn"`
	EnabledValue  *xValue `xml:"enabledValue"`
	DisabledValue *xValue `xml:"disabledValue"`
	EnabledList   *xList  `xml:"enabledList"`
	DisabledList  *xList  `xml:"disabledList"`
	Elements      struct {
		List []xElement `xml:",any"`
	} `xml:"elements"`
}

type xCategory struct {
	Name        string `xml:"name,attr"`
	DisplayName string `xml:"displayName,attr"`
	ExplainText string `xml:"explainText,attr"`
	Parent      *struct {
		Ref string `xml:"ref,attr"`
	} `xml:"parentCategory"`
}

type xADMX struct {
	Target struct {
		Prefix    string `xml:"prefix,attr"`
		Namespace string `xml:"namespace,attr"`
	} `xml:"policyNamespaces>target"`
	Using []struct {
		Prefix    string `xml:"prefix,attr"`
		Namespace string `xml:"namespace,attr"`
	} `xml:"policyNamespaces>using"`
	Categories  []xCategory `xml:"categories>category"`
	Policies    []xPolicy   `xml:"policies>policy"`
	Definitions []struct {
		Name        string `xml:"name,attr"`
		DisplayName string `xml:"displayName,attr"`
	} `xml:"supportedOn>definitions>definition"`
}

type xPresControl struct {
	XMLName xml.Name
	RefID   string `xml:"refId,attr"`
	Default string `xml:"defaultValue,attr"`
	DefItem string `xml:"defaultItem,attr"`
	Checked string `xml:"defaultChecked,attr"`
	Text    string `xml:",chardata"`
	Label   string `xml:"label"`
}

type xADML struct {
	Strings []struct {
		ID   string `xml:"id,attr"`
		Text string `xml:",chardata"`
	} `xml:"resources>stringTable>string"`
	Presentations []struct {
		ID       string         `xml:"id,attr"`
		Controls []xPresControl `xml:",any"`
	} `xml:"resources>presentationTable>presentation"`
}

type presControl struct {
	label   string
	def     string
	defItem string
	checked string
}

type resources struct {
	strings map[string]string
	pres    map[string]map[string]presControl
}

func decodeXML(b []byte, v any) error {
	b = bytes.TrimPrefix(b, []byte{0xEF, 0xBB, 0xBF})
	d := xml.NewDecoder(bytes.NewReader(b))
	d.Strict = false
	d.CharsetReader = func(charset string, in io.Reader) (io.Reader, error) { return in, nil }
	return d.Decode(v)
}

func parseADML(b []byte) (*resources, error) {
	var x xADML
	if err := decodeXML(b, &x); err != nil {
		return nil, err
	}
	r := &resources{strings: map[string]string{}, pres: map[string]map[string]presControl{}}
	for _, s := range x.Strings {
		r.strings[s.ID] = strings.TrimSpace(s.Text)
	}
	for _, p := range x.Presentations {
		m := map[string]presControl{}
		for _, c := range p.Controls {
			if c.RefID == "" {
				continue
			}
			label := strings.TrimSpace(c.Text)
			if label == "" {
				label = strings.TrimSpace(c.Label)
			}
			m[c.RefID] = presControl{label: label, def: c.Default, defItem: c.DefItem, checked: c.Checked}
		}
		r.pres[p.ID] = m
	}
	return r, nil
}

var resRe = regexp.MustCompile(`^\$\((string|presentation)\.([^)]*)\)$`)

func (r *resources) str(ref string) string {
	if r == nil {
		return ref
	}
	m := resRe.FindStringSubmatch(ref)
	if m == nil || m[1] != "string" {
		return ref
	}
	if s, ok := r.strings[m[2]]; ok {
		return s
	}
	return m[2]
}

func (r *resources) presentation(ref string) map[string]presControl {
	if r == nil {
		return nil
	}
	m := resRe.FindStringSubmatch(ref)
	if m == nil || m[1] != "presentation" {
		return nil
	}
	return r.pres[m[2]]
}

func num(s string) (uint64, bool) {
	n, err := strconv.ParseUint(strings.TrimSpace(s), 10, 64)
	return n, err == nil
}

func toValue(v xValue) *Value {
	switch {
	case v.Decimal != nil:
		n, _ := num(v.Decimal.Value)
		return &Value{Type: "DWord", Num: n}
	case v.LongDecimal != nil:
		n, _ := num(v.LongDecimal.Value)
		return &Value{Type: "QWord", Num: n}
	case v.String != nil:
		return &Value{Type: "String", Str: *v.String}
	case v.Delete != nil:
		return &Value{Type: "Delete"}
	}
	return nil
}

func toList(l *xList, defKey string) []ListItem {
	if l == nil {
		return nil
	}
	var out []ListItem
	for _, it := range l.Items {
		v := toValue(it.Value)
		if v == nil {
			continue
		}
		key := it.Key
		if key == "" {
			key = l.DefaultKey
		}
		if key == "" {
			key = defKey
		}
		out = append(out, ListItem{Key: key, ValueName: it.ValueName, Value: *v})
	}
	return out
}

func isTrue(s string) bool { return strings.EqualFold(strings.TrimSpace(s), "true") }

// Source is the template files of one language: each ADMX by its file name, and the ADML of the same name.
type Source struct {
	Lang string
	ADMX map[string][]byte
	ADML map[string][]byte
	// Hash is carried into the catalogue; the caller computes it from the files' own hashes.
	Hash string
}

// Build reads a set of templates. A file that does not parse is listed in Problems and skipped; one bad third-party
// template does not hide the rest.
func Build(src Source) *Catalogue {
	c := &Catalogue{
		Lang: src.Lang, Hash: src.Hash, Categories: map[string]*Category{}, byID: map[string]*Policy{},
		support: map[string]string{}, byCat: map[string][]*Policy{},
	}
	names := make([]string, 0, len(src.ADMX))
	for n := range src.ADMX {
		names = append(names, n)
	}
	sort.Strings(names)
	type parsed struct {
		file string
		x    xADMX
		res  *resources
		pfx  map[string]string
	}
	var files []parsed
	for _, n := range names {
		var x xADMX
		if err := decodeXML(src.ADMX[n], &x); err != nil {
			c.Problems = append(c.Problems, fmt.Sprintf("%s: %v", n, err))
			continue
		}
		var res *resources
		base := strings.TrimSuffix(strings.TrimSuffix(n, ".admx"), ".ADMX")
		for k, b := range src.ADML {
			if strings.EqualFold(strings.TrimSuffix(k, ".adml"), base) {
				r, err := parseADML(b)
				if err != nil {
					c.Problems = append(c.Problems, fmt.Sprintf("%s: %v", k, err))
				} else {
					res = r
				}
				break
			}
		}
		pfx := map[string]string{x.Target.Prefix: x.Target.Namespace}
		for _, u := range x.Using {
			pfx[u.Prefix] = u.Namespace
		}
		files = append(files, parsed{file: n, x: x, res: res, pfx: pfx})
	}
	for _, f := range files {
		ns := f.x.Target.Namespace
		for _, d := range f.x.Definitions {
			c.support[ns+":"+d.Name] = f.res.str(d.DisplayName)
		}
		for _, cat := range f.x.Categories {
			id := ns + ":" + cat.Name
			cc := &Category{ID: id, Display: f.res.str(cat.DisplayName), Explain: f.res.str(cat.ExplainText)}
			if cat.Parent != nil {
				cc.Parent = resolveRef(cat.Parent.Ref, ns, f.pfx)
			}
			c.Categories[id] = cc
		}
	}
	for _, f := range files {
		ns := f.x.Target.Namespace
		for _, xp := range f.x.Policies {
			p := &Policy{
				ID: ns + ":" + xp.Name, Name: xp.Name, Class: xp.Class, Display: f.res.str(xp.DisplayName), Explain: f.res.str(xp.ExplainText),
				Key: xp.Key, ValueName: xp.ValueName, File: f.file,
			}
			if p.Class == "" {
				p.Class = "Both"
			}
			if xp.Parent != nil {
				p.Category = resolveRef(xp.Parent.Ref, ns, f.pfx)
			}
			if xp.SupportedOn != nil {
				ref := resolveRef(xp.SupportedOn.Ref, ns, f.pfx)
				p.SupportedOn = c.support[ref]
			}
			if xp.EnabledValue != nil {
				p.EnabledValue = toValue(*xp.EnabledValue)
			}
			if xp.DisabledValue != nil {
				p.DisabledValue = toValue(*xp.DisabledValue)
			}
			p.EnabledList = toList(xp.EnabledList, xp.Key)
			p.DisabledList = toList(xp.DisabledList, xp.Key)
			pres := f.res.presentation(xp.Presentation)
			for _, xe := range xp.Elements.List {
				p.Elements = append(p.Elements, buildElement(xe, xp.Key, f.res, pres))
			}
			p.lower = strings.ToLower(p.Display + "\n" + p.Explain + "\n" + p.Key + "\n" + p.ValueName + "\n" + p.Name)
			c.Policies = append(c.Policies, p)
			c.byID[p.ID] = p
		}
	}
	sort.SliceStable(c.Policies, func(i, j int) bool {
		return strings.ToLower(c.Policies[i].Display) < strings.ToLower(c.Policies[j].Display)
	})
	for _, p := range c.Policies {
		c.byCat[p.Category] = append(c.byCat[p.Category], p)
	}
	var ids []string
	for id := range c.Categories {
		ids = append(ids, id)
	}
	sort.Slice(ids, func(i, j int) bool {
		return strings.ToLower(c.Categories[ids[i]].Display) < strings.ToLower(c.Categories[ids[j]].Display)
	})
	for _, id := range ids {
		cat := c.Categories[id]
		if _, ok := c.Categories[cat.Parent]; ok && cat.Parent != id {
			c.Categories[cat.Parent].Children = append(c.Categories[cat.Parent].Children, id)
		} else {
			c.Roots = append(c.Roots, id)
		}
	}
	return c
}

func resolveRef(ref, ns string, pfx map[string]string) string {
	if i := strings.Index(ref, ":"); i >= 0 {
		if n, ok := pfx[ref[:i]]; ok {
			return n + ":" + ref[i+1:]
		}
		return ref
	}
	return ns + ":" + ref
}

func buildElement(x xElement, policyKey string, res *resources, pres map[string]presControl) Element {
	e := Element{
		ID: x.ID, Type: x.XMLName.Local, Key: x.Key, ValueName: x.ValueName, Required: isTrue(x.Required), StoreText: isTrue(x.StoreText),
		Expandable: isTrue(x.Expandable), Additive: isTrue(x.Additive), Explicit: isTrue(x.Explicit), Prefix: x.Prefix,
	}
	if e.Key == "" {
		e.Key = policyKey
	}
	switch e.Type {
	case "decimal", "longDecimal":
		lo, hi := uint64(0), uint64(4294967295)
		if e.Type == "longDecimal" {
			hi = 1<<64 - 1
		}
		if n, ok := num(x.MinValue); ok {
			lo = n
		}
		if n, ok := num(x.MaxValue); ok {
			hi = n
		}
		e.Min, e.Max = &lo, &hi
	case "text", "multiText":
		if n, err := strconv.Atoi(x.MaxLength); err == nil {
			e.MaxLength = n
		} else if e.Type == "text" {
			e.MaxLength = 1023
		}
	case "boolean":
		if x.TrueValue != nil {
			e.TrueValue = toValue(*x.TrueValue)
		}
		if x.FalseValue != nil {
			e.FalseValue = toValue(*x.FalseValue)
		}
		e.TrueList, e.FalseList = toList(x.TrueList, e.Key), toList(x.FalseList, e.Key)
	case "enum":
		for _, it := range x.Items {
			v := toValue(it.Value)
			if v == nil {
				continue
			}
			e.Items = append(e.Items, EnumItem{Display: res.str(it.DisplayName), Value: *v, List: toList(it.ValueList, e.Key)})
		}
	}
	if pc, ok := pres[x.ID]; ok {
		e.Label = pc.label
		switch e.Type {
		case "decimal", "longDecimal":
			if n, ok := num(pc.def); ok {
				e.Default = n
			}
		case "text", "multiText":
			if pc.def != "" {
				e.Default = pc.def
			}
		case "boolean":
			e.Default = isTrue(pc.checked)
		case "enum":
			i, _ := strconv.Atoi(pc.defItem)
			e.Default = i
		}
	}
	return e
}
