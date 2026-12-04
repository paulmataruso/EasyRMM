// Package gpp reads and edits the Group Policy Preferences files of a GPO (ADR-0083 section 4, slice 5): the XML of Drive Maps, Printers,
// Files, Folders, Environment, Shortcuts, Scheduled Tasks and the rest, with item-level targeting. The format is Microsoft's open
// specification (MS-GPPREF). It works on bytes read from a backup the controller made and returns bytes for Import-GPO; it never writes
// SYSVOL. Every item keeps the attributes and elements it has, including ones this package does not know.
//
// What it will not do: write a credential (an item that carries a cpassword or any password attribute is shown and refused: the editor
// has no password field, and a stored cpassword is decryptable by any domain user, MS14-025), or use a class identifier that is not in
// Microsoft's table (kinds.go holds the table of MS-GPPREF; a new item or file takes its identifiers from it).
package gpp

import (
	"bytes"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"
)

// Attr is an attribute, in the order the file has it.
type Attr struct {
	Name  string `json:"name"`
	Value string `json:"value"`
}

// Node is an element: its attributes in order, its children, and its text when it has no children.
type Node struct {
	Name     string
	Attrs    []Attr
	Children []*Node
	Text     string
}

// File is a preferences XML file.
type File struct {
	Decl string
	Root *Node
}

// MaxFile bounds what is read; MaxItems bounds the items of one file and MaxDepth the nesting of its elements.
const (
	MaxFile  = 1 << 20
	MaxItems = 500
	MaxDepth = 24
)

// ErrFormat is a file that is not a preferences file.
var ErrFormat = errors.New("not a valid preferences file")

// Parse reads a preferences file (UTF-8, as Windows writes them; a byte order mark is accepted).
func Parse(b []byte) (*File, error) {
	if len(b) > MaxFile {
		return nil, fmt.Errorf("%w: too large", ErrFormat)
	}
	b = bytes.TrimPrefix(b, []byte{0xEF, 0xBB, 0xBF})
	if !utf8.Valid(b) {
		return nil, fmt.Errorf("%w: not UTF-8", ErrFormat)
	}
	f := &File{Decl: `<?xml version="1.0" encoding="utf-8"?>`}
	if bytes.HasPrefix(bytes.TrimSpace(b), []byte("<?xml")) {
		t := bytes.TrimSpace(b)
		if end := bytes.Index(t, []byte("?>")); end > 0 {
			f.Decl = string(t[:end+2])
		}
	}
	d := xml.NewDecoder(bytes.NewReader(b))
	d.Strict = true
	d.CharsetReader = func(_ string, in io.Reader) (io.Reader, error) { return in, nil }
	var stack []*Node
	var text strings.Builder
	for {
		tok, err := d.Token()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil, fmt.Errorf("%w: %w", ErrFormat, err)
		}
		switch t := tok.(type) {
		case xml.StartElement:
			if len(stack) >= MaxDepth {
				return nil, fmt.Errorf("%w: nested too deep", ErrFormat)
			}
			n := &Node{Name: t.Name.Local}
			for _, a := range t.Attr {
				n.Attrs = append(n.Attrs, Attr{Name: a.Name.Local, Value: a.Value})
			}
			if len(stack) == 0 {
				if f.Root != nil {
					return nil, fmt.Errorf("%w: more than one root", ErrFormat)
				}
				f.Root = n
			} else {
				p := stack[len(stack)-1]
				p.Children = append(p.Children, n)
			}
			stack = append(stack, n)
			text.Reset()
		case xml.EndElement:
			n := stack[len(stack)-1]
			if len(n.Children) == 0 {
				n.Text = text.String()
			}
			text.Reset()
			stack = stack[:len(stack)-1]
		case xml.CharData:
			if len(stack) > 0 {
				text.Write(t)
			}
		}
	}
	if f.Root == nil {
		return nil, fmt.Errorf("%w: no content", ErrFormat)
	}
	return f, nil
}

func esc(s string) string {
	var sb bytes.Buffer
	_ = xml.EscapeText(&sb, []byte(s))
	return strings.ReplaceAll(sb.String(), "&#xA;", "\n")
}

func escAttr(s string) string {
	r := strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;", `"`, "&quot;", "\n", "&#xA;", "\r", "&#xD;", "\t", "&#x9;")
	return r.Replace(s)
}

func (n *Node) write(sb *strings.Builder) {
	sb.WriteString("<" + n.Name)
	for _, a := range n.Attrs {
		sb.WriteString(" " + a.Name + `="` + escAttr(a.Value) + `"`)
	}
	if len(n.Children) == 0 && n.Text == "" {
		sb.WriteString("/>")
		return
	}
	sb.WriteString(">")
	if len(n.Children) == 0 {
		sb.WriteString(esc(n.Text))
	}
	for _, c := range n.Children {
		c.write(sb)
	}
	sb.WriteString("</" + n.Name + ">")
}

// Bytes writes the file as Windows does: the declaration, then the tree, in UTF-8.
func (f *File) Bytes() []byte {
	var sb strings.Builder
	sb.WriteString(f.Decl + "\r\n")
	f.Root.write(&sb)
	sb.WriteString("\r\n")
	return []byte(sb.String())
}

// Get returns an attribute's value.
func (n *Node) Get(name string) (string, bool) {
	for _, a := range n.Attrs {
		if a.Name == name {
			return a.Value, true
		}
	}
	return "", false
}

// Set sets an attribute, keeping its place when it has one.
func (n *Node) Set(name, value string) {
	for i, a := range n.Attrs {
		if a.Name == name {
			n.Attrs[i].Value = value
			return
		}
	}
	n.Attrs = append(n.Attrs, Attr{Name: name, Value: value})
}

// Del removes an attribute.
func (n *Node) Del(name string) {
	for i, a := range n.Attrs {
		if a.Name == name {
			n.Attrs = append(n.Attrs[:i], n.Attrs[i+1:]...)
			return
		}
	}
}

// Child returns the first child element of that name.
func (n *Node) Child(name string) *Node {
	for _, c := range n.Children {
		if c.Name == name {
			return c
		}
	}
	return nil
}

// String is the element as XML text.
func (n *Node) String() string {
	var sb strings.Builder
	n.write(&sb)
	return sb.String()
}

func (n *Node) clone() *Node {
	c := &Node{Name: n.Name, Text: n.Text, Attrs: append([]Attr(nil), n.Attrs...)}
	for _, k := range n.Children {
		c.Children = append(c.Children, k.clone())
	}
	return c
}

// Item is a preference item: an element with a uid and a Properties element, in any collection of the file.
type Item struct {
	UID      string   `json:"uid"`
	Name     string   `json:"name"`
	Kind     string   `json:"kind"` // the element's name: Drive, SharedPrinter, File, ...
	Action   string   `json:"action"`
	Disabled bool     `json:"disabled"`
	Props    []Attr   `json:"props"`
	Filters  []Filter `json:"filters"`
	// Secret says the item carries a stored password; it is shown and cannot be edited.
	Secret bool `json:"secret"`
	// Collection is the name of the folder collection the item is in, if any.
	Collection string `json:"collection"`
	// Nested is what the Properties element holds besides attributes (a scheduled task's triggers, a TaskV2's whole task, the
	// Internet Settings' values): elements, in order. It is empty for a type whose properties are attributes only.
	Nested []XML `json:"nested,omitempty"`
}

// Filter is an item-level targeting filter: a kind (the element's name, from the specification's list), the AND or OR that joins it to the
// one before, NOT, its other attributes, and, for a collection of filters, its children.
type Filter struct {
	Kind     string   `json:"kind"`
	Bool     string   `json:"bool"`
	Not      bool     `json:"not"`
	Attrs    []Attr   `json:"attrs"`
	Children []Filter `json:"children,omitempty"`
}

var uidRe = regexp.MustCompile(`^\{[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\}$`)

// secretAttr says an attribute holds a credential.
func secretAttr(name string) bool {
	l := strings.ToLower(name)
	return strings.Contains(l, "password") || strings.Contains(l, "cpassword") || l == "secret"
}

func isItem(n *Node) bool {
	_, has := n.Get("uid")
	return has && n.Child("Properties") != nil
}

func walk(n *Node, coll string, visit func(item, parent *Node, coll string)) {
	for _, c := range n.Children {
		if isItem(c) {
			visit(c, n, coll)
			continue
		}
		if c.Name != "Properties" && c.Name != "Filters" {
			name, _ := c.Get("name")
			walk(c, name, visit)
		}
	}
}

// Items lists the items of the file in order.
func (f *File) Items() []Item {
	var out []Item
	walk(f.Root, "", func(n, _ *Node, coll string) {
		it := Item{Kind: n.Name, Collection: coll}
		it.UID, _ = n.Get("uid")
		it.Name, _ = n.Get("name")
		if d, ok := n.Get("disabled"); ok && d == "1" {
			it.Disabled = true
		}
		p := n.Child("Properties")
		it.Props = append([]Attr(nil), p.Attrs...)
		it.Action, _ = p.Get("action")
		for _, c := range p.Children {
			it.Nested = append(it.Nested, readXML(c))
		}
		for _, a := range append(append([]Attr(nil), n.Attrs...), p.Attrs...) {
			if secretAttr(a.Name) && a.Value != "" {
				it.Secret = true
			}
		}
		if fl := n.Child("Filters"); fl != nil {
			it.Filters = readFilters(fl)
		}
		out = append(out, it)
	})
	return out
}

func readFilters(n *Node) []Filter {
	out := []Filter{}
	for _, c := range n.Children {
		fl := Filter{Kind: c.Name}
		for _, a := range c.Attrs {
			switch a.Name {
			case "bool":
				fl.Bool = a.Value
			case "not":
				fl.Not = a.Value == "1"
			default:
				fl.Attrs = append(fl.Attrs, a)
			}
		}
		if len(c.Children) > 0 {
			fl.Children = readFilters(c)
		}
		out = append(out, fl)
	}
	return out
}

var (
	attrNameRe = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9_]{0,40}$`)
	filterKind = regexp.MustCompile(`^Filter[A-Za-z]{2,30}$`)
)

// CheckAttrs says why a list of attributes is not allowed, or "". Credentials are never written.
func CheckAttrs(attrs []Attr, max int) string {
	if len(attrs) > max {
		return fmt.Sprintf("At most %d attributes.", max)
	}
	seen := map[string]bool{}
	for _, a := range attrs {
		switch {
		case !attrNameRe.MatchString(a.Name):
			return fmt.Sprintf("%q is not an attribute name.", a.Name)
		case secretAttr(a.Name):
			return "EasyRMM does not write a password into a preference."
		case seen[a.Name]:
			return fmt.Sprintf("%q is given twice.", a.Name)
		case len(a.Value) > 2048 || strings.ContainsRune(a.Value, 0) || !utf8.ValidString(a.Value) || strings.ContainsAny(a.Value, "\r\n"):
			return fmt.Sprintf("The value of %s is too long or holds a character that is not allowed.", a.Name)
		}
		seen[a.Name] = true
	}
	return ""
}

// CheckFilters says why a filter tree is not allowed, or "".
func CheckFilters(fs []Filter, depth int) string {
	if depth > 4 {
		return "Filters are nested at most four deep."
	}
	if len(fs) > 30 {
		return "At most 30 filters."
	}
	for _, f := range fs {
		if !filterKind.MatchString(f.Kind) {
			return fmt.Sprintf("%q is not a filter kind.", f.Kind)
		}
		if f.Bool != "" && f.Bool != "AND" && f.Bool != "OR" {
			return "A filter is joined with AND or OR."
		}
		for _, a := range f.Attrs {
			if a.Name == "bool" || a.Name == "not" {
				return "AND, OR and NOT are set on the filter, not as attributes."
			}
		}
		if msg := CheckAttrs(f.Attrs, 20); msg != "" {
			return msg
		}
		if msg := CheckFilters(f.Children, depth+1); msg != "" {
			return msg
		}
	}
	return ""
}

func filterNode(f Filter) *Node {
	n := &Node{Name: f.Kind}
	bl := f.Bool
	if bl == "" {
		bl = "AND"
	}
	n.Attrs = append(n.Attrs, Attr{"bool", bl}, Attr{"not", map[bool]string{true: "1", false: "0"}[f.Not]})
	n.Attrs = append(n.Attrs, f.Attrs...)
	for _, c := range f.Children {
		n.Children = append(n.Children, filterNode(c))
	}
	return n
}

func (f *File) find(uid string) (item, parent *Node, idx int) {
	walk(f.Root, "", func(n, p *Node, _ string) {
		if u, _ := n.Get("uid"); strings.EqualFold(u, uid) && item == nil {
			item, parent = n, p
		}
	})
	if item != nil {
		for i, c := range parent.Children {
			if c == item {
				idx = i
			}
		}
	}
	return
}

func (f *File) count() int {
	n := 0
	walk(f.Root, "", func(_, _ *Node, _ string) { n++ })
	return n
}

// Stamp formats the "changed" time of an item; tests replace it.
var Stamp = func() string { return time.Now().UTC().Format("2006-01-02 15:04:05") }

func (f *File) touch(item *Node) {
	if s := Stamp(); s != "" {
		item.Set("changed", s)
	}
}

func (f *File) guard(item *Node) error {
	for _, a := range item.Attrs {
		if secretAttr(a.Name) && a.Value != "" {
			return errors.New("this item holds a stored password, which EasyRMM does not edit or re-save; remove the password in the Group Policy Management Console")
		}
	}
	for _, a := range item.Child("Properties").Attrs {
		if secretAttr(a.Name) && a.Value != "" {
			return errors.New("this item holds a stored password, which EasyRMM does not edit or re-save; remove the password in the Group Policy Management Console")
		}
	}
	return nil
}

// Update changes an item: its name, its properties (set and removed attributes of Properties), whether it is disabled, and its filters
// (nil leaves them). Properties and filters a request does not mention are kept.
func (f *File) Update(uid, name string, set []Attr, unset []string, disabled *bool, filters *[]Filter) error {
	item, _, _ := f.find(uid)
	if item == nil {
		return fmt.Errorf("the file has no item %s", uid)
	}
	if err := f.guard(item); err != nil {
		return err
	}
	if msg := CheckAttrs(set, 40); msg != "" {
		return errors.New(msg)
	}
	if filters != nil {
		if msg := CheckFilters(*filters, 0); msg != "" {
			return errors.New(msg)
		}
	}
	before := item.String()
	if name != "" {
		if len(name) > 255 || strings.ContainsAny(name, "\r\n\x00") {
			return errors.New("that name is not allowed")
		}
		item.Set("name", name)
	}
	props := item.Child("Properties")
	for _, a := range set {
		props.Set(a.Name, a.Value)
	}
	for _, k := range unset {
		props.Del(k)
	}
	if disabled != nil {
		if *disabled {
			item.Set("disabled", "1")
		} else {
			item.Del("disabled")
		}
	}
	if filters != nil {
		item.Children = withoutFilters(item.Children)
		if len(*filters) > 0 {
			fl := &Node{Name: "Filters"}
			for _, x := range *filters {
				fl.Children = append(fl.Children, filterNode(x))
			}
			item.Children = append(item.Children, fl)
		}
	}
	if item.String() != before {
		f.touch(item)
	}
	return nil
}

func withoutFilters(cs []*Node) []*Node {
	out := cs[:0]
	for _, c := range cs {
		if c.Name != "Filters" {
			out = append(out, c)
		}
	}
	return out
}

// Remove deletes an item.
func (f *File) Remove(uid string) error {
	item, parent, idx := f.find(uid)
	if item == nil {
		return fmt.Errorf("the file has no item %s", uid)
	}
	parent.Children = append(parent.Children[:idx], parent.Children[idx+1:]...)
	return nil
}

// Duplicate adds a copy of an item after it, with a new identifier (newUID) and name. The copy has the original's class identifiers, so
// it is an item Windows understands; this is how a preference is added.
func (f *File) Duplicate(uid, newUID, name string) error {
	item, parent, idx := f.find(uid)
	if item == nil {
		return fmt.Errorf("the file has no item %s", uid)
	}
	if !uidRe.MatchString(newUID) {
		return errors.New("that is not an identifier")
	}
	if err := f.guard(item); err != nil {
		return err
	}
	if f.count() >= MaxItems {
		return fmt.Errorf("a file holds at most %d items", MaxItems)
	}
	c := item.clone()
	c.Set("uid", strings.ToUpper(newUID))
	if name != "" {
		if len(name) > 255 || strings.ContainsAny(name, "\r\n\x00") {
			return errors.New("that name is not allowed")
		}
		c.Set("name", name)
	}
	c.Del("disabled")
	f.touch(c)
	parent.Children = append(parent.Children[:idx+1], append([]*Node{c}, parent.Children[idx+1:]...)...)
	return nil
}

// Move shifts an item up (-1) or down (+1) among its siblings; order is the order they apply in.
func (f *File) Move(uid string, delta int) error {
	item, parent, idx := f.find(uid)
	if item == nil {
		return fmt.Errorf("the file has no item %s", uid)
	}
	j := idx + delta
	if j < 0 || j >= len(parent.Children) || (delta != 1 && delta != -1) {
		return errors.New("the item cannot move that way")
	}
	parent.Children[idx], parent.Children[j] = parent.Children[j], parent.Children[idx]
	return nil
}
