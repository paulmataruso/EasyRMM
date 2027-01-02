package splash

import (
	"image/color"
	"testing"
)

func TestPaletteForThemes(t *testing.T) {
	dark := PaletteFor("", "")
	if dark.Bg != (color.NRGBA{0x0b, 0x0f, 0x17, 0xff}) {
		t.Fatalf("default theme is not dark: %+v", dark.Bg)
	}
	if PaletteFor("dark", "").Bg != dark.Bg {
		t.Fatal("dark did not match the default")
	}
	light := PaletteFor("Light", "") // case-insensitive
	if light.Bg != (color.NRGBA{0xff, 0xff, 0xff, 0xff}) {
		t.Fatalf("light theme background: %+v", light.Bg)
	}
}

func TestPaletteAccentOverride(t *testing.T) {
	p := PaletteFor("dark", "#ff8800")
	if p.Accent != (color.NRGBA{0xff, 0x88, 0x00, 0xff}) {
		t.Fatalf("accent override: %+v", p.Accent)
	}
	// A bad accent leaves the theme's own accent in place.
	if PaletteFor("dark", "not-a-color").Accent != PaletteFor("dark", "").Accent {
		t.Fatal("a bad accent changed the palette")
	}
}

func TestParseHexColor(t *testing.T) {
	cases := []struct {
		in   string
		ok   bool
		want color.NRGBA
	}{
		{"#fff", true, color.NRGBA{0xff, 0xff, 0xff, 0xff}},
		{"#000000", true, color.NRGBA{0, 0, 0, 0xff}},
		{"#1a2B3c", true, color.NRGBA{0x1a, 0x2b, 0x3c, 0xff}},
		{"#abc", true, color.NRGBA{0xaa, 0xbb, 0xcc, 0xff}},
		{"fff", false, color.NRGBA{}},
		{"#ff", false, color.NRGBA{}},
		{"#gggggg", false, color.NRGBA{}},
		{"", false, color.NRGBA{}},
	}
	for _, c := range cases {
		got, ok := parseHexColor(c.in)
		if ok != c.ok || (ok && got != c.want) {
			t.Fatalf("parseHexColor(%q) = %+v,%v want %+v,%v", c.in, got, ok, c.want, c.ok)
		}
	}
}
