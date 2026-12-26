// Package wallpaperdesign is the designed session wallpaper (ADR-0142): the
// versioned JSON document the console's editor writes, the facts its text
// fields are filled with, and the renderer. The agent draws with it on the
// device and the server draws the editor's preview with the same code.
package wallpaperdesign

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"slices"
	"strings"
	"unicode/utf8"
)

// SchemaVersion is the document version this build reads and writes.
const SchemaVersion = 1

// Limits of a document.
const (
	MaxLayers      = 20
	MaxTextRunes   = 2000
	MaxDocument    = 64 << 10
	MaxAssetBytes  = 32 << 20
	MaxAssetPixels = 3840 // the longer side of a stored picture
)

// Layer kinds.
const (
	KindText  = "text"
	KindImage = "image"
)

// The fonts a text layer may use: the Go fonts.
const (
	FontSans     = "sans"
	FontSansBold = "sans-bold"
	FontMono     = "mono"
)

// Anchors are the nine places a layer is positioned from.
var Anchors = []string{"top-left", "top", "top-right", "left", "center", "right", "bottom-left", "bottom", "bottom-right"}

// Fits are how a background picture covers the screen.
var Fits = []string{"fill", "fit", "stretch", "center", "tile"}

// Fields are the names a text may carry in braces.
var Fields = []string{
	"device.name", "device.ip", "device.os", "device.uptime", "device.user", "device.domain", "device.serial", "device.model",
	"org.name", "site.name", "technician.name", "date",
}

// Design is the document.
type Design struct {
	SchemaVersion int        `json:"schemaVersion"`
	Background    Background `json:"background"`
	// Layers are drawn in order: the first is at the bottom.
	Layers []Layer `json:"layers"`
}

// Background is what is drawn first.
type Background struct {
	Color string `json:"color"`
	// Image is the SHA-256 of an uploaded picture, "" for none.
	Image   string   `json:"image,omitempty"`
	Fit     string   `json:"fit,omitempty"`
	Overlay *Overlay `json:"overlay,omitempty"`
}

// Overlay is a color laid over the background so that text stays readable.
type Overlay struct {
	Color   string  `json:"color"`
	Opacity float64 `json:"opacity"`
}

// Layer is a text box or a picture. X and Y are percentages of the screen's
// width and height: the distance inward from the anchored edge, or from the
// middle (right and down positive) on a centered axis.
type Layer struct {
	ID     string  `json:"id"`
	Type   string  `json:"type"`
	Anchor string  `json:"anchor"`
	X      float64 `json:"x"`
	Y      float64 `json:"y"`

	// Picture layers: the asset, its width in percent of the screen's
	// width (the height follows), and its opacity.
	Image   string  `json:"image,omitempty"`
	Width   float64 `json:"width,omitempty"`
	Opacity float64 `json:"opacity,omitempty"`

	// Text layers. Size is the font size in percent of the screen's height,
	// MaxWidth the width the text wraps at in percent of the screen's
	// width. A tab in a line starts a second column, aligned across the
	// layer's lines; LabelColor colors what is before it.
	Text        string   `json:"text,omitempty"`
	Font        string   `json:"font,omitempty"`
	Size        float64  `json:"size,omitempty"`
	MaxWidth    float64  `json:"maxWidth,omitempty"`
	Color       string   `json:"color,omitempty"`
	LabelColor  string   `json:"labelColor,omitempty"`
	Align       string   `json:"align,omitempty"`
	LineSpacing float64  `json:"lineSpacing,omitempty"`
	Shadow      bool     `json:"shadow,omitempty"`
	Outline     bool     `json:"outline,omitempty"`
	Panel       *Overlay `json:"panel,omitempty"`
}

// Default is the built-in design: the picture the agent draws without one,
// expressed as a document so that it can be duplicated and previewed.
func Default() *Design {
	return &Design{
		SchemaVersion: SchemaVersion,
		Background:    Background{Color: "#1b1f2a"},
		Layers: []Layer{{
			ID: "details", Type: KindText, Anchor: "top-right", X: 2.5, Y: 4.4,
			Text: "Host\t{device.name}\nIP\t{device.ip}\nOS\t{device.os}\nUptime\t{device.uptime}\n" +
				"Organization\t{org.name}\nSite\t{site.name}\nRemote session\t{technician.name}",
			Font: FontMono, Size: 2.2, MaxWidth: 50, Color: "#f2f5fa", LabelColor: "#8aa4c8", Align: "left", LineSpacing: 1.3,
			Panel: &Overlay{Color: "#10131a", Opacity: 0.88},
		}},
	}
}

var (
	colorRE = regexp.MustCompile(`^#[0-9a-fA-F]{6}$`)
	hashRE  = regexp.MustCompile(`^[0-9a-f]{64}$`)
	idRE    = regexp.MustCompile(`^[A-Za-z0-9_-]{1,40}$`)
)

// IsHash says whether s is a lowercase SHA-256 in hex.
func IsHash(s string) bool { return hashRE.MatchString(s) }

// Hash is the SHA-256 of b in lowercase hex.
func Hash(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

// ErrSchema is a document of a version this build does not read.
var ErrSchema = errors.New("wallpaperdesign: unknown schema version")

// Parse reads and checks a document.
func Parse(b []byte) (*Design, error) {
	if len(b) > MaxDocument {
		return nil, errors.New("the design is too large")
	}
	var d Design
	if err := json.Unmarshal(b, &d); err != nil {
		return nil, fmt.Errorf("the design is not valid JSON: %w", err)
	}
	if d.SchemaVersion != SchemaVersion {
		return nil, ErrSchema
	}
	if err := d.Validate(); err != nil {
		return nil, err
	}
	return &d, nil
}

// Assets are the pictures the document uses, once each, in order.
func (d *Design) Assets() []string {
	var out []string
	add := func(h string) {
		if h != "" && !slices.Contains(out, h) {
			out = append(out, h)
		}
	}
	add(d.Background.Image)
	for _, l := range d.Layers {
		add(l.Image)
	}
	return out
}

func between(v, lo, hi float64) bool { return v >= lo && v <= hi }

func (o *Overlay) validate(what string) error {
	if o != nil && (!colorRE.MatchString(o.Color) || !between(o.Opacity, 0, 1)) {
		return fmt.Errorf("%s needs a color like #000000 and an opacity from 0 to 1", what)
	}
	return nil
}

// Validate checks every value against its range. The messages are shown to
// the person editing.
func (d *Design) Validate() error {
	if d.SchemaVersion != SchemaVersion {
		return ErrSchema
	}
	b := d.Background
	if !colorRE.MatchString(b.Color) {
		return errors.New("the background color must look like #1b1f2a")
	}
	if b.Image != "" && (!IsHash(b.Image) || !slices.Contains(Fits, b.Fit)) {
		return errors.New("the background picture needs an uploaded picture and a fit")
	}
	if err := b.Overlay.validate("the background overlay"); err != nil {
		return err
	}
	if len(d.Layers) > MaxLayers {
		return fmt.Errorf("a design holds at most %d layers", MaxLayers)
	}
	seen := map[string]bool{}
	for i := range d.Layers {
		l := &d.Layers[i]
		if !idRE.MatchString(l.ID) || seen[l.ID] {
			return errors.New("every layer needs an id of its own")
		}
		seen[l.ID] = true
		if err := l.validate(); err != nil {
			return fmt.Errorf("layer %d: %w", i+1, err)
		}
	}
	return nil
}

func (l *Layer) validate() error {
	if !slices.Contains(Anchors, l.Anchor) {
		return errors.New("unknown anchor")
	}
	if !between(l.X, -100, 100) || !between(l.Y, -100, 100) {
		return errors.New("the position must be from -100 to 100 percent")
	}
	switch l.Type {
	case KindImage:
		if !IsHash(l.Image) {
			return errors.New("the picture has not been uploaded")
		}
		if !between(l.Width, 1, 100) || !between(l.Opacity, 0, 1) {
			return errors.New("the width must be from 1 to 100 percent and the opacity from 0 to 1")
		}
	case KindText:
		if strings.TrimSpace(l.Text) == "" || utf8.RuneCountInString(l.Text) > MaxTextRunes {
			return fmt.Errorf("the text must be 1 to %d characters", MaxTextRunes)
		}
		if l.Font != FontSans && l.Font != FontSansBold && l.Font != FontMono {
			return errors.New("unknown font")
		}
		if !between(l.Size, 0.5, 20) || !between(l.MaxWidth, 5, 100) || !between(l.LineSpacing, 0.8, 3) {
			return errors.New("the size must be 0.5 to 20, the wrap width 5 to 100 and the line spacing 0.8 to 3")
		}
		if !colorRE.MatchString(l.Color) || (l.LabelColor != "" && !colorRE.MatchString(l.LabelColor)) {
			return errors.New("colors must look like #ffffff")
		}
		if l.Align != "left" && l.Align != "center" && l.Align != "right" {
			return errors.New("unknown alignment")
		}
		return l.Panel.validate("the panel")
	default:
		return errors.New("unknown layer type")
	}
	return nil
}
