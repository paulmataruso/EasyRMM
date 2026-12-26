package wallpaperdesign

import (
	"errors"
	"flag"
	"image"
	"image/color"
	"image/png"
	"math"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

var (
	update = flag.Bool("update", false, "rewrite the golden pictures")
	out    = flag.String("out", "", "also write full-size pictures to this folder")
)

var sample = map[string]string{
	"device.name": "ACCT-LT-014", "device.ip": "192.168.10.42, 10.8.0.6", "device.os": "Microsoft Windows 11 Pro 24H2",
	"device.uptime": "3 d 4 h", "device.user": `NORTHWIND\j.rivera`, "device.domain": "northwind.local",
	"device.serial": "5CG1234XYZ", "device.model": "EliteBook 840 G9", "org.name": "Northwind Traders", "site.name": "Head office",
	"technician.name": "Sam Technician", "date": "2026-12-26",
}

var (
	backgroundHash = strings.Repeat("a", 64)
	logoHash       = strings.Repeat("b", 64)
)

// pictures are a stand-in wallpaper (a light to dark sweep) and logo (a ring
// with a clear middle).
func pictures() map[string]image.Image {
	bg := image.NewRGBA(image.Rect(0, 0, 1280, 720))
	for y := range 720 {
		for x := range 1280 {
			bg.SetRGBA(x, y, color.RGBA{uint8(40 + x/7), uint8(90 + y/6), uint8(200 - x/12), 0xff})
		}
	}
	logo := image.NewNRGBA(image.Rect(0, 0, 400, 160))
	for y := range 160 {
		for x := range 400 {
			d := math.Hypot(float64(x-80), float64(y-80))
			if (d < 72 && d > 40) || (x > 180 && x < 390 && (y/28)%2 == 1 && y > 28 && y < 140) {
				logo.SetNRGBA(x, y, color.NRGBA{0xff, 0xb0, 0x20, 0xff})
			}
		}
	}
	return map[string]image.Image{backgroundHash: bg, logoHash: logo}
}

func text(id, anchor, s string) Layer {
	return Layer{ID: id, Type: KindText, Anchor: anchor, X: 2, Y: 3, Text: s, Font: FontSans, Size: 2.2, MaxWidth: 40,
		Color: "#ffffff", Align: "left", LineSpacing: 1.25, Shadow: true}
}

func branded() *Design {
	d := Default()
	d.Background = Background{Color: "#000000", Image: backgroundHash, Fit: "fill", Overlay: &Overlay{Color: "#000000", Opacity: 0.35}}
	title := text("title", "bottom-left", "{org.name}\n{site.name}")
	title.Font, title.Size, title.Outline = FontSansBold, 4.5, true
	help := text("help", "bottom-right", "Support: 555-0100\nSigned in as {device.user}\n{device.model} {device.serial}")
	help.Align = "right"
	d.Layers = append(d.Layers,
		Layer{ID: "logo", Type: KindImage, Anchor: "top-left", X: 2, Y: 3, Image: logoHash, Width: 18, Opacity: 0.9}, title, help)
	return d
}

func anchored() *Design {
	d := &Design{SchemaVersion: SchemaVersion, Background: Background{Color: "#203040"}}
	for _, a := range Anchors {
		l := text(a, a, a+"\n{device.name}")
		l.Panel = &Overlay{Color: "#000000", Opacity: 0.5}
		d.Layers = append(d.Layers, l)
	}
	return d
}

func long() *Design {
	l := text("long", "top-left", "Name\t{device.name}\nNote\t"+strings.Repeat("this value is long and wraps under its own column, ", 4)+
		"\nAnUnbrokenWord"+strings.Repeat("x", 90))
	l.Panel = &Overlay{Color: "#000000", Opacity: 0.6}
	c := text("centered", "bottom", "Centered text over two lines,\nthe second is shorter")
	c.Align, c.Font = "center", FontMono
	return &Design{SchemaVersion: SchemaVersion, Background: Background{Color: "#30343c"}, Layers: []Layer{l, c}}
}

func TestGolden(t *testing.T) {
	cases := []struct {
		name string
		d    *Design
		w, h int
	}{
		{"default-16x9", Default(), 960, 540},
		{"branded-16x9", branded(), 960, 540},
		{"branded-16x10", branded(), 960, 600},
		{"branded-4x3", branded(), 800, 600},
		{"branded-21x9", branded(), 1260, 540},
		{"anchors", anchored(), 960, 540},
		{"long-text", long(), 960, 540},
	}
	assets := pictures()
	for _, c := range cases {
		if err := c.d.Validate(); err != nil {
			t.Fatalf("%s: %v", c.name, err)
		}
		got := Render(c.d, assets, sample, c.w, c.h)
		if *out != "" {
			write(t, filepath.Join(*out, c.name+".png"), Render(c.d, assets, sample, c.w*2, c.h*2))
		}
		path := filepath.Join("testdata", "golden", c.name+".png")
		if *update {
			write(t, path, got)
			continue
		}
		f, err := os.Open(path) //nolint:gosec // a golden file
		if err != nil {
			t.Fatal(err)
		}
		want, err := png.Decode(f)
		_ = f.Close()
		if err != nil {
			t.Fatal(err)
		}
		if want.Bounds() != got.Bounds() {
			t.Fatalf("%s: size %v", c.name, got.Bounds())
		}
		// Rounding of the anti-aliasing may differ between processors.
		different := 0
		for y := range c.h {
			for x := range c.w {
				r, g, b, _ := want.At(x, y).RGBA()
				p := got.RGBAAt(x, y)
				if far(r, p.R) || far(g, p.G) || far(b, p.B) {
					different++
				}
			}
		}
		if different > c.w*c.h/1000 {
			t.Errorf("%s: %d pixels differ from the golden picture; look, then run with -update", c.name, different)
		}
	}
}

func far(w uint32, g uint8) bool { return math.Abs(float64(w>>8)-float64(g)) > 8 }

func write(t *testing.T, path string, img image.Image) {
	t.Helper()
	f, err := os.Create(path) //nolint:gosec // a test's own file
	if err != nil {
		t.Fatal(err)
	}
	if err := png.Encode(f, img); err != nil {
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
}

func TestLinesAndFields(t *testing.T) {
	got := lines("Host\t{device.name}\r\nUser\t{device.user}\n{device.domain} {device.serial}\n\nplain {nothing}", map[string]string{"device.name": " PC\x001 ", "device.serial": "S"})
	if len(got) != 4 || got[0].value != "PC1" || got[1].value != " S" || got[2].value != "" || got[3].value != "plain {nothing}" {
		t.Fatalf("%+v", got)
	}
}

func TestPlace(t *testing.T) {
	for anchor, want := range map[string]image.Point{
		"top-left": {10, 20}, "top": {460, 20}, "top-right": {890, 20}, "left": {10, 245}, "center": {460, 245},
		"right": {890, 245}, "bottom-left": {10, 430}, "bottom": {460, 430}, "bottom-right": {890, 430},
	} {
		x, y := 1.0, 4.0
		if anchor == "top" || anchor == "center" || anchor == "bottom" {
			x = 1
		}
		got := place(anchor, x, y, 100, 50, 1000, 500)
		switch anchor {
		case "top", "center", "bottom":
			want.X = 460
		}
		if anchor == "left" || anchor == "center" || anchor == "right" {
			want.Y = 245
		}
		if got != want {
			t.Errorf("%s: %v, want %v", anchor, got, want)
		}
	}
	if got := place("top-left", -50, 200, 100, 50, 1000, 500); got != image.Pt(0, 450) {
		t.Fatalf("off screen: %v", got)
	}
}

func TestBackgroundFitsAndMissingPictures(t *testing.T) {
	red := image.NewRGBA(image.Rect(0, 0, 10, 20))
	for i := 0; i < len(red.Pix); i += 4 {
		red.Pix[i], red.Pix[i+3] = 0xff, 0xff
	}
	for fit, at := range map[string][2]bool{ // the corner, the middle
		"fill": {true, true}, "stretch": {true, true}, "tile": {true, true}, "fit": {false, true}, "center": {false, true},
	} {
		d := &Design{SchemaVersion: 1, Background: Background{Color: "#000000", Image: logoHash, Fit: fit}}
		img := Render(d, map[string]image.Image{logoHash: red}, nil, 100, 60)
		if (img.RGBAAt(0, 0).R > 200) != at[0] || (img.RGBAAt(50, 30).R > 200) != at[1] {
			t.Errorf("%s: corner %v middle %v", fit, img.RGBAAt(0, 0), img.RGBAAt(50, 30))
		}
	}
	// A picture that is not there, an empty one and a tall one break nothing.
	d := branded()
	Render(d, nil, sample, 320, 320)
	Render(d, map[string]image.Image{logoHash: image.NewRGBA(image.Rect(0, 0, 0, 0)), backgroundHash: image.NewRGBA(image.Rectangle{})}, nil, 320, 320)
	d.Layers = []Layer{{ID: "tall", Type: KindImage, Anchor: "center", Image: logoHash, Width: 100, Opacity: 1}}
	Render(d, map[string]image.Image{logoHash: red}, nil, 400, 100)
}

func TestParseAndValidate(t *testing.T) {
	ok := `{"schemaVersion":1,"background":{"color":"#000000"},"layers":[]}`
	if _, err := Parse([]byte(ok)); err != nil {
		t.Fatal(err)
	}
	if _, err := Parse([]byte(`{"schemaVersion":2}`)); !errors.Is(err, ErrSchema) {
		t.Fatal(err)
	}
	for _, bad := range []string{"{", strings.Repeat(" ", MaxDocument+1), `{"schemaVersion":1,"background":{"color":"red"}}`} {
		if _, err := Parse([]byte(bad)); err == nil {
			t.Fatalf("accepted %.60s", bad)
		}
	}
	for name, breakIt := range map[string]func(d *Design){
		"version":       func(d *Design) { d.SchemaVersion = 0 },
		"bg image":      func(d *Design) { d.Background.Image = "x" },
		"bg fit":        func(d *Design) { d.Background.Fit = "cover" },
		"overlay":       func(d *Design) { d.Background.Overlay.Opacity = 2 },
		"layers":        func(d *Design) { d.Layers = make([]Layer, MaxLayers+1) },
		"id":            func(d *Design) { d.Layers[1].ID = d.Layers[0].ID },
		"anchor":        func(d *Design) { d.Layers[0].Anchor = "middle" },
		"position":      func(d *Design) { d.Layers[0].X = 101 },
		"type":          func(d *Design) { d.Layers[0].Type = "video" },
		"empty text":    func(d *Design) { d.Layers[0].Text = "  " },
		"font":          func(d *Design) { d.Layers[0].Font = "comic" },
		"size":          func(d *Design) { d.Layers[0].Size = 40 },
		"color":         func(d *Design) { d.Layers[0].LabelColor = "blue" },
		"align":         func(d *Design) { d.Layers[0].Align = "justify" },
		"panel":         func(d *Design) { d.Layers[0].Panel.Color = "" },
		"picture":       func(d *Design) { d.Layers[1].Image = "" },
		"picture width": func(d *Design) { d.Layers[1].Width = 0 },
	} {
		d := branded()
		breakIt(d)
		if d.Validate() == nil {
			t.Errorf("%s was accepted", name)
		}
	}
	if got := branded().Assets(); len(got) != 2 || got[0] != backgroundHash {
		t.Fatal(got)
	}
	if Font(FontMono) == nil || Font("x") != nil || !IsHash(Hash(nil)) {
		t.Fatal("helpers")
	}
}

func BenchmarkRender4K(b *testing.B) {
	d, assets := branded(), pictures()
	for b.Loop() {
		Render(d, assets, sample, 3840, 2160)
	}
}
