package quickassist

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"image"
	"image/color"
	"image/gif"
	"image/jpeg"
	"image/png"
	"strings"
	"testing"
)

func pngOf(t *testing.T, w, h int) []byte {
	t.Helper()
	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	for i := 0; i < len(img.Pix); i += 4 {
		img.Pix[i+1], img.Pix[i+3] = 100, 255
	}
	var b bytes.Buffer
	if err := png.Encode(&b, img); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func dims(t *testing.T, b []byte) (int, int) {
	t.Helper()
	c, err := png.DecodeConfig(bytes.NewReader(b))
	if err != nil {
		t.Fatalf("the result is not a PNG: %v", err)
	}
	return c.Width, c.Height
}

func TestProcessLogoKeepsOnlyPixels(t *testing.T) {
	// A PNG with a text chunk and trailing bytes comes back as a plain PNG.
	src := pngOf(t, 100, 50)
	dirty := append(append([]byte{}, src...), []byte("<script>alert(1)</script>")...)
	out, sum, err := ProcessLogo(dirty)
	if err != nil {
		t.Fatal(err)
	}
	if w, h := dims(t, out); w != 100 || h != 50 {
		t.Errorf("size %dx%d: a small picture is not scaled up", w, h)
	}
	if bytes.Contains(out, []byte("script")) {
		t.Error("trailing data survived")
	}
	h := sha256.Sum256(out)
	if sum != hex.EncodeToString(h[:]) {
		t.Error("the hash is not the result's")
	}
	// The same pixels give the same bytes: the hash names the picture.
	if _, again, _ := ProcessLogo(src); again != sum {
		t.Error("not deterministic")
	}
}

func TestProcessLogoScalesDownKeepingProportions(t *testing.T) {
	for _, c := range []struct{ w, h, wantW, wantH int }{
		{1024, 512, 256, 128}, {512, 1024, 128, 256}, {300, 300, 256, 256}, {257, 16, 256, 15},
	} {
		out, _, err := ProcessLogo(pngOf(t, c.w, c.h))
		if err != nil {
			t.Fatalf("%dx%d: %v", c.w, c.h, err)
		}
		if w, h := dims(t, out); w != c.wantW || h != c.wantH {
			t.Errorf("%dx%d became %dx%d, want %dx%d", c.w, c.h, w, h, c.wantW, c.wantH)
		}
	}
}

func TestProcessLogoAcceptsAJPEG(t *testing.T) {
	var b bytes.Buffer
	if err := jpeg.Encode(&b, image.NewRGBA(image.Rect(0, 0, 80, 40)), nil); err != nil {
		t.Fatal(err)
	}
	out, _, err := ProcessLogo(b.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	if w, h := dims(t, out); w != 80 || h != 40 {
		t.Errorf("%dx%d", w, h)
	}
}

func TestProcessLogoRefusesHostileFiles(t *testing.T) {
	var g bytes.Buffer
	_ = gif.Encode(&g, image.NewPaletted(image.Rect(0, 0, 32, 32), color.Palette{color.Black, color.White}), nil)
	// 4097x4097 grey compresses to a few KB: a small file that would need
	// 16 MB of pixels to decode.
	bomb := image.NewGray(image.Rect(0, 0, MaxLogoSide+1, MaxLogoSide+1))
	var bb bytes.Buffer
	if err := png.Encode(&bb, bomb); err != nil {
		t.Fatal(err)
	}
	wide := pngOf(t, MaxLogoSide+1, 16)
	good := pngOf(t, 64, 64)
	for name, in := range map[string][]byte{
		"nil":           nil,
		"text":          []byte("hello"),
		"program":       append([]byte("MZ"), make([]byte, 200)...),
		"gif":           g.Bytes(),
		"svg":           []byte(`<svg xmlns="http://www.w3.org/2000/svg"><script/></svg>`),
		"truncated png": good[:len(good)/2],
		"header only":   good[:33],
		"truncated jpeg": func() []byte {
			var b bytes.Buffer
			_ = jpeg.Encode(&b, image.NewRGBA(image.Rect(0, 0, 64, 64)), nil)
			return b.Bytes()[:200]
		}(),
		"too small":       pngOf(t, 8, 8),
		"too wide":        wide,
		"decompression":   bb.Bytes(),
		"over the limit":  make([]byte, MaxLogoUpload+1),
		"png magic alone": []byte("\x89PNG\r\n\x1a\n"),
	} {
		out, sum, err := ProcessLogo(in)
		if err == nil || out != nil || sum != "" {
			t.Errorf("%s was accepted", name)
		}
	}
}

func TestCleanBrandText(t *testing.T) {
	ok := map[string]string{"  Acme IT  ": "Acme IT", "Zoë & Söhne — 日本語": "Zoë & Söhne — 日本語", "": ""}
	for in, want := range ok {
		if got, err := CleanBrandText("title", in, 60, false); err != nil || got != want {
			t.Errorf("%q: %q %v", in, got, err)
		}
	}
	if got, err := CleanBrandText("message", "a\r\nb\nc", 300, true); err != nil || got != "a\nb\nc" {
		t.Errorf("multiline: %q %v", got, err)
	}
	for name, in := range map[string]string{
		"newline in a title": "a\nb", "bell": "a\x07", "zero width": "a\u200bb", "bidi override": "a\u202eb", "line sep": "a b",
		"too long": strings.Repeat("é", 61), "invalid utf8": "a\xffb", "nul": "a\x00b",
	} {
		if _, err := CleanBrandText("title", in, 60, false); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
	// The limit counts characters, not bytes.
	if _, err := CleanBrandText("title", strings.Repeat("é", 60), 60, false); err != nil {
		t.Errorf("60 characters refused: %v", err)
	}
}
