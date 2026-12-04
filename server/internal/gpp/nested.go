package gpp

import (
	"errors"
	"fmt"
	"regexp"
	"strings"
	"unicode/utf8"
)

// Nested properties (ADR-0083 amendment 40). Most preference items keep their settings as attributes of Properties. Scheduled Tasks keep
// triggers inside it (<Triggers><Trigger .../></Triggers>), a TaskV2 holds a whole Task Scheduler document, and the Internet Settings
// items hold their values as elements; MS-GPPREF sections 2.2.1.18 and 2.2.1.10 and their examples in 4.2 show the shape. XML is that
// content as a tree the console sends and shows. It is checked the way attributes are (names, sizes, no password) and never executed.

// XML is an element inside an item's Properties.
type XML struct {
	Name     string `json:"name"`
	Attrs    []Attr `json:"attrs,omitempty"`
	Text     string `json:"text,omitempty"`
	Children []XML  `json:"children,omitempty"`
}

// Limits of a nested tree.
const (
	MaxNestedNodes = 400
	MaxNestedDepth = 10
	MaxNestedText  = 4096
)

var xmlNameRe = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9_]{0,60}$`)

// itemAttrNames are the attributes of an item itself (not its Properties) that a request may set: the specification's presentation and
// context attributes. The class identifier, uid, name, status, changed and disabled are made or changed by the package.
var itemAttrNames = map[string]bool{"image": true, "userContext": true, "removePolicy": true, "bypassErrors": true, "desc": true}

// CheckItemAttrs says why attributes of the item element itself are not allowed, or "".
func CheckItemAttrs(attrs []Attr) string {
	for _, a := range attrs {
		if !itemAttrNames[a.Name] {
			return fmt.Sprintf("%q is not an attribute of an item that can be set here.", a.Name)
		}
	}
	return CheckAttrs(attrs, 5)
}

// CheckXML says why a nested tree is not allowed, or "".
func CheckXML(xs []XML) string {
	n := 0
	return checkXML(xs, 1, &n)
}

func checkXML(xs []XML, depth int, n *int) string {
	if depth > MaxNestedDepth {
		return fmt.Sprintf("Elements are nested at most %d deep.", MaxNestedDepth)
	}
	for _, x := range xs {
		*n++
		if *n > MaxNestedNodes {
			return fmt.Sprintf("At most %d elements.", MaxNestedNodes)
		}
		if !xmlNameRe.MatchString(x.Name) {
			return fmt.Sprintf("%q is not an element name.", x.Name)
		}
		if secretAttr(x.Name) {
			return "EasyRMM does not write a password into a preference."
		}
		if msg := CheckAttrs(x.Attrs, 60); msg != "" {
			return msg
		}
		if len(x.Text) > MaxNestedText || strings.ContainsRune(x.Text, 0) || !utf8.ValidString(x.Text) {
			return "The text of " + x.Name + " is too long or holds a character that is not allowed."
		}
		if x.Text != "" && len(x.Children) > 0 {
			return x.Name + " has text and elements; it can have only one."
		}
		if msg := checkXML(x.Children, depth+1, n); msg != "" {
			return msg
		}
	}
	return ""
}

func xmlNode(x XML) *Node {
	n := &Node{Name: x.Name, Attrs: append([]Attr(nil), x.Attrs...), Text: x.Text}
	for _, c := range x.Children {
		n.Children = append(n.Children, xmlNode(c))
	}
	return n
}

func readXML(n *Node) XML {
	x := XML{Name: n.Name, Attrs: append([]Attr(nil), n.Attrs...), Text: n.Text}
	for _, c := range n.Children {
		x.Children = append(x.Children, readXML(c))
	}
	return x
}

// AddNested is Add for an item with nested properties and attributes of its own. itemAttrs are set on the item element (image, desc, ...).
func (f *File) AddNested(kind, uid, name string, itemAttrs, props []Attr, nested []XML, disabled bool, filters []Filter) error {
	if msg := CheckXML(nested); msg != "" {
		return errors.New(msg)
	}
	if msg := CheckItemAttrs(itemAttrs); msg != "" {
		return errors.New(msg)
	}
	if err := f.Add(kind, uid, name, props, disabled, filters); err != nil {
		return err
	}
	item, _, _ := f.find(strings.ToUpper(uid))
	if item == nil {
		return errors.New("the item was not added")
	}
	for _, a := range itemAttrs {
		item.Set(a.Name, a.Value)
	}
	p := item.Child("Properties")
	for _, x := range nested {
		p.Children = append(p.Children, xmlNode(x))
	}
	return nil
}

// SetNested replaces what an item's Properties holds besides attributes with a new tree, and sets attributes of the item itself.
func (f *File) SetNested(uid string, itemAttrs []Attr, nested []XML) error {
	item, _, _ := f.find(uid)
	if item == nil {
		return fmt.Errorf("the file has no item %s", uid)
	}
	if err := f.guard(item); err != nil {
		return err
	}
	if msg := CheckXML(nested); msg != "" {
		return errors.New(msg)
	}
	if msg := CheckItemAttrs(itemAttrs); msg != "" {
		return errors.New(msg)
	}
	before := item.String()
	for _, a := range itemAttrs {
		item.Set(a.Name, a.Value)
	}
	p := item.Child("Properties")
	p.Children = nil
	for _, x := range nested {
		p.Children = append(p.Children, xmlNode(x))
	}
	if item.String() != before {
		f.touch(item)
	}
	return nil
}
