package wallpaperdesign

import (
	"image"
	"image/color"
	"math"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"unicode"

	"golang.org/x/image/draw"
	"golang.org/x/image/font"
	"golang.org/x/image/font/gofont/gobold"
	"golang.org/x/image/font/gofont/gomono"
	"golang.org/x/image/font/gofont/goregular"
	"golang.org/x/image/font/opentype"
	"golang.org/x/image/math/fixed"
)

// Font returns the TrueType file of a font name, nil for an unknown one.
func Font(name string) []byte {
	switch name {
	case FontSans:
		return goregular.TTF
	case FontSansBold:
		return gobold.TTF
	case FontMono:
		return gomono.TTF
	}
	return nil
}

var parsed = sync.OnceValue(func() map[string]*opentype.Font {
	out := map[string]*opentype.Font{}
	for _, n := range []string{FontSans, FontSansBold, FontMono} {
		if f, err := opentype.Parse(Font(n)); err == nil {
			out[n] = f
		}
	}
	return out
})

var fieldRE = regexp.MustCompile(`\{([a-z]+(?:\.[a-z]+)?)\}`)

// expand fills the fields of s from facts. It reports how many known fields s
// held and how many of them had a value. A name that is not a field stays as
// written.
func expand(s string, facts map[string]string) (out string, held, filled int) {
	out = fieldRE.ReplaceAllStringFunc(s, func(m string) string {
		name := m[1 : len(m)-1]
		for _, f := range Fields {
			if f == name {
				held++
				v := strings.Map(func(r rune) rune {
					if unicode.IsControl(r) {
						return -1
					}
					return r
				}, strings.TrimSpace(facts[name]))
				if v != "" {
					filled++
				}
				return v
			}
		}
		return m
	})
	return out, held, filled
}

type line struct {
	label, value string
	column       bool
}

// lines fills a text's fields. A line whose fields are all empty is left out,
// so that a fact the device does not have leaves no label behind.
func lines(text string, facts map[string]string) []line {
	var out []line
	for _, raw := range strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n") {
		l := line{value: raw}
		if before, after, ok := strings.Cut(raw, "\t"); ok {
			l = line{label: before, value: strings.ReplaceAll(after, "\t", " "), column: true}
		}
		label, h1, f1 := expand(l.label, facts)
		value, h2, f2 := expand(l.value, facts)
		if h1+h2 > 0 && f1+f2 == 0 {
			continue
		}
		l.label, l.value = label, value
		out = append(out, l)
	}
	return out
}

// wrap breaks s into parts no wider than width, at spaces where it can.
func wrap(face font.Face, s string, width int) []string {
	fits := func(r []rune) bool { return font.MeasureString(face, string(r)).Ceil() <= width }
	r := []rune(s)
	var out []string
	for !fits(r) && len(r) > 1 {
		n := 1
		for n < len(r) && fits(r[:n+1]) {
			n++
		}
		cut := n
		for i := n; i > n/2; i-- {
			if r[i] == ' ' || r[i-1] == ',' {
				cut = i
				break
			}
		}
		out = append(out, strings.TrimRight(string(r[:cut]), " "))
		r = []rune(strings.TrimLeft(string(r[cut:]), " "))
	}
	return append(out, string(r))
}

func parseColor(s string) color.RGBA {
	n, _ := strconv.ParseUint(strings.TrimPrefix(s, "#"), 16, 32)
	return color.RGBA{uint8(n >> 16), uint8(n >> 8), uint8(n), 0xff} //nolint:gosec // the three bytes of a color
}

func fill(dst *image.RGBA, r image.Rectangle, c color.RGBA, opacity float64) {
	// A premultiplied color drawn Over is image/draw's fast path.
	a := math.Round(255 * min(1, max(0, opacity)))
	at := func(v uint8) uint8 { return uint8(math.Round(float64(v) * a / 255)) }
	draw.Draw(dst, r, image.NewUniform(color.RGBA{at(c.R), at(c.G), at(c.B), uint8(a)}), image.Point{}, draw.Over)
}

// place is the top left corner of a box of w by h on a screen of sw by sh.
func place(anchor string, x, y float64, w, h, sw, sh int) image.Point {
	dx, dy := int(math.Round(x*float64(sw)/100)), int(math.Round(y*float64(sh)/100))
	p := image.Pt((sw-w)/2+dx, (sh-h)/2+dy)
	if strings.HasSuffix(anchor, "left") {
		p.X = dx
	}
	if strings.HasSuffix(anchor, "right") {
		p.X = sw - w - dx
	}
	if strings.HasPrefix(anchor, "top") {
		p.Y = dy
	}
	if strings.HasPrefix(anchor, "bottom") {
		p.Y = sh - h - dy
	}
	// A layer stays on the screen whatever its offset.
	p.X = max(0, min(p.X, sw-w))
	p.Y = max(0, min(p.Y, sh-h))
	return p
}

// Render draws a design for a screen of width by height pixels. assets are
// the decoded pictures by SHA-256; one that is missing is left out. The same
// input always gives the same picture.
func Render(d *Design, assets map[string]image.Image, facts map[string]string, width, height int) *image.RGBA {
	img := image.NewRGBA(image.Rect(0, 0, width, height))
	draw.Draw(img, img.Bounds(), image.NewUniform(parseColor(d.Background.Color)), image.Point{}, draw.Src)
	if bg := assets[d.Background.Image]; bg != nil {
		drawBackground(img, bg, d.Background.Fit)
	}
	if o := d.Background.Overlay; o != nil {
		fill(img, img.Bounds(), parseColor(o.Color), o.Opacity)
	}
	for _, l := range d.Layers {
		switch l.Type {
		case KindImage:
			drawPicture(img, assets[l.Image], l)
		case KindText:
			drawTextLayer(img, l, facts)
		}
	}
	return img
}

func drawBackground(dst *image.RGBA, src image.Image, fit string) {
	sw, sh := dst.Bounds().Dx(), dst.Bounds().Dy()
	iw, ih := src.Bounds().Dx(), src.Bounds().Dy()
	if iw <= 0 || ih <= 0 {
		return
	}
	switch fit {
	case "stretch":
		draw.ApproxBiLinear.Scale(dst, dst.Bounds(), src, src.Bounds(), draw.Over, nil)
	case "center":
		at := image.Pt((sw-iw)/2, (sh-ih)/2)
		draw.Draw(dst, image.Rectangle{at, at.Add(image.Pt(iw, ih))}, src, src.Bounds().Min, draw.Over)
	case "tile":
		for y := 0; y < sh; y += ih {
			for x := 0; x < sw; x += iw {
				draw.Draw(dst, image.Rect(x, y, x+iw, y+ih), src, src.Bounds().Min, draw.Over)
			}
		}
	default: // fill and fit
		k := max(float64(sw)/float64(iw), float64(sh)/float64(ih))
		if fit == "fit" {
			k = min(float64(sw)/float64(iw), float64(sh)/float64(ih))
		}
		w, h := int(math.Round(float64(iw)*k)), int(math.Round(float64(ih)*k))
		at := image.Pt((sw-w)/2, (sh-h)/2)
		// Enlarging needs only the four nearest pixels, which is much
		// faster; shrinking needs them all.
		var scaler draw.Scaler = draw.BiLinear
		if k >= 1 {
			scaler = draw.ApproxBiLinear
		}
		scaler.Scale(dst, image.Rectangle{at, at.Add(image.Pt(w, h))}, src, src.Bounds(), draw.Over, nil)
	}
}

func drawPicture(dst *image.RGBA, src image.Image, l Layer) {
	if src == nil || src.Bounds().Empty() {
		return
	}
	sw, sh := dst.Bounds().Dx(), dst.Bounds().Dy()
	iw, ih := float64(src.Bounds().Dx()), float64(src.Bounds().Dy())
	w := float64(sw) * l.Width / 100
	h := w * ih / iw
	if h > float64(sh) {
		w, h = float64(sh)*iw/ih, float64(sh)
	}
	wi, hi := max(1, int(math.Round(w))), max(1, int(math.Round(h)))
	scaled := image.NewRGBA(image.Rect(0, 0, wi, hi))
	draw.CatmullRom.Scale(scaled, scaled.Bounds(), src, src.Bounds(), draw.Src, nil)
	at := place(l.Anchor, l.X, l.Y, wi, hi, sw, sh)
	a := uint8(math.Round(255 * min(1, max(0, l.Opacity))))
	draw.DrawMask(dst, image.Rectangle{at, at.Add(image.Pt(wi, hi))}, scaled, image.Point{}, image.NewUniform(color.Alpha{a}), image.Point{}, draw.Over)
}

// Shape of a text box, in parts of the font size. The editor lays text out
// with the same numbers (web/src/pages/settings/wallpaper/layout.ts).
const (
	panelPad  = 0.6  // inside a panel, around the text
	columnGap = 1.2  // between the two columns
	baseline  = 0.35 // below a line's middle
)

func drawTextLayer(dst *image.RGBA, l Layer, facts map[string]string) {
	f := parsed()[l.Font]
	if f == nil {
		return
	}
	sw, sh := dst.Bounds().Dx(), dst.Bounds().Dy()
	size := max(6, float64(sh)*l.Size/100)
	face, err := opentype.NewFace(f, &opentype.FaceOptions{Size: size, DPI: 72, Hinting: font.HintingNone})
	if err != nil {
		return
	}
	defer func() { _ = face.Close() }()
	src := lines(l.Text, facts)
	if len(src) == 0 {
		return
	}
	measure := func(s string) int { return font.MeasureString(face, s).Ceil() }
	pad := 0
	if l.Panel != nil {
		pad = int(math.Round(size * panelPad))
	}
	maxW := max(1, int(float64(sw)*l.MaxWidth/100)-2*pad)
	column := 0
	for _, s := range src {
		if s.column {
			column = max(column, measure(s.label)+int(math.Round(size*columnGap)))
		}
	}
	column = min(column, maxW*2/3)
	type row struct {
		label, value string
		column       bool
	}
	var rows []row
	textW := 0
	for _, s := range src {
		room := maxW
		if s.column {
			room = max(1, maxW-column)
		}
		for n, part := range wrap(face, s.value, room) {
			r := row{value: part, column: s.column}
			if n == 0 {
				r.label = s.label
			}
			w := measure(part)
			if s.column {
				w += column
			}
			textW = max(textW, w)
			rows = append(rows, r)
		}
	}
	advance := int(math.Round(size * l.LineSpacing))
	w, h := textW+2*pad, advance*len(rows)+2*pad
	at := place(l.Anchor, l.X, l.Y, w, h, sw, sh)
	if l.Panel != nil {
		fill(dst, image.Rectangle{at, at.Add(image.Pt(w, h))}, parseColor(l.Panel.Color), l.Panel.Opacity)
	}
	textColor := parseColor(l.Color)
	labelColor := textColor
	if l.LabelColor != "" {
		labelColor = parseColor(l.LabelColor)
	}
	put := func(s string, x, y int, c color.RGBA) {
		if s == "" {
			return
		}
		at := func(dx, dy int, c color.Color) {
			d := font.Drawer{Dst: dst, Src: image.NewUniform(c), Face: face, Dot: fixed.P(x+dx, y+dy)}
			d.DrawString(s)
		}
		if l.Shadow {
			o := max(1, int(math.Round(size/12)))
			at(o, o, color.RGBA{A: 0xb0})
		}
		if l.Outline {
			o := max(1, int(math.Round(size/18)))
			for _, p := range [...][2]int{{-1, -1}, {0, -1}, {1, -1}, {-1, 0}, {1, 0}, {-1, 1}, {0, 1}, {1, 1}} {
				at(p[0]*o, p[1]*o, color.RGBA{A: 0xff})
			}
		}
		at(0, 0, c)
	}
	for i, r := range rows {
		y := at.Y + pad + i*advance + advance/2 + int(math.Round(size*baseline))
		x := at.X + pad
		if r.column {
			put(r.label, x, y, labelColor)
			put(r.value, x+column, y, textColor)
			continue
		}
		switch l.Align {
		case "center":
			x += (textW - measure(r.value)) / 2
		case "right":
			x += textW - measure(r.value)
		}
		put(r.value, x, y, textColor)
	}
}
