package docs

import (
	"archive/zip"
	"bytes"
	"image"
	"image/color"
	"image/gif"
	"image/jpeg"
	"image/png"
	"strings"
	"testing"

	"github.com/google/uuid"
)

func TestCleanFileName(t *testing.T) {
	for _, tc := range []struct{ in, want string }{
		{"plan.pdf", "plan.pdf"},
		{"..%5C..%5Cevil%2Fpassword.txt", "password.txt"},
		{"C%3A%5CUsers%5Cme%5Cdiagram.vsdx", "diagram.vsdx"},
		{"%2E%2Ehidden.txt", "hidden.txt"},
		{"trailing.txt.%20.", "trailing.txt"},
		{"a%00b%0Ac.txt", "abc.txt"},
		{"%C3%A9t%C3%A9.png", "été.png"},
		{"", "attachment"},
		{"...", "attachment"},
		{"dir%2F", "attachment"},
	} {
		got, err := CleanFileName(tc.in)
		if err != nil || got != tc.want {
			t.Errorf("CleanFileName(%q) = %q, %v; want %q", tc.in, got, err, tc.want)
		}
	}
	for _, bad := range []string{"%ff", "%zz", strings.Repeat("a", 256)} {
		if got, err := CleanFileName(bad); err == nil {
			t.Errorf("CleanFileName(%q) = %q, want an error", bad, got)
		}
	}
	if _, err := CleanFileName(strings.Repeat("a", 255)); err != nil {
		t.Errorf("255 bytes: %v", err)
	}
}

func zipOf(t *testing.T, files map[string]string) []byte {
	t.Helper()
	var b bytes.Buffer
	zw := zip.NewWriter(&b)
	for name, body := range files {
		w, err := zw.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = w.Write([]byte(body))
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func testImage(w, h int) image.Image {
	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	for y := range h {
		for x := range w {
			img.Set(x, y, color.NRGBA{uint8(x), uint8(y), 7, 255})
		}
	}
	return img
}

func TestCheckAttachment(t *testing.T) {
	var p, j, g bytes.Buffer
	_ = png.Encode(&p, testImage(8, 8))
	_ = jpeg.Encode(&j, testImage(8, 8), nil)
	_ = gif.Encode(&g, testImage(8, 8), nil)
	docx := zipOf(t, map[string]string{"[Content_Types].xml": "<x/>", "word/document.xml": "<d/>"})
	xlsx := zipOf(t, map[string]string{"[Content_Types].xml": "<x/>", "xl/workbook.xml": "<d/>"})
	pptx := zipOf(t, map[string]string{"[Content_Types].xml": "<x/>", "ppt/presentation.xml": "<d/>"})
	vsdx := zipOf(t, map[string]string{"[Content_Types].xml": "<x/>", "visio/document.xml": "<d/>"})
	odt := zipOf(t, map[string]string{"mimetype": "application/vnd.oasis.opendocument.text"})
	ods := zipOf(t, map[string]string{"mimetype": "application/vnd.oasis.opendocument.spreadsheet"})
	odp := zipOf(t, map[string]string{"mimetype": "application/vnd.oasis.opendocument.presentation"})

	ok := []struct {
		name string
		body []byte
		want string
	}{
		{"a.PDF", []byte("%PDF-1.7 x"), "application/pdf"},
		{"a.png", p.Bytes(), "image/png"},
		{"a.jpg", j.Bytes(), "image/jpeg"},
		{"a.jpeg", j.Bytes(), "image/jpeg"},
		{"a.gif", g.Bytes(), "image/gif"},
		{"a.webp", []byte("RIFF\x00\x00\x00\x00WEBPVP8 "), "image/webp"},
		{"a.docx", docx, "application/vnd.openxmlformats-officedocument.wordprocessingml.document"},
		{"a.xlsx", xlsx, "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"},
		{"a.pptx", pptx, "application/vnd.openxmlformats-officedocument.presentationml.presentation"},
		{"a.vsdx", vsdx, "application/vnd.ms-visio.drawing"},
		{"a.odt", odt, "application/vnd.oasis.opendocument.text"},
		{"a.ods", ods, "application/vnd.oasis.opendocument.spreadsheet"},
		{"a.odp", odp, "application/vnd.oasis.opendocument.presentation"},
		{"a.txt", []byte("plain"), "text/plain"},
		{"a.md", []byte("<!-- c -->\n# T"), "text/markdown"},
		{"a.csv", []byte("a,b\n1,2"), "text/csv"},
		{"a.json", []byte(`{"a":1}`), "application/json"},
		{"a.yaml", []byte("a: 1"), "application/yaml"},
		{"a.drawio", []byte(`<mxfile host="x"></mxfile>`), "application/vnd.jgraph.mxfile"},
		{"a.svg", []byte(`<svg xmlns="http://www.w3.org/2000/svg"></svg>`), "image/svg+xml"},
		{"a.ini", []byte("[a]\nb=c"), "text/plain"},
	}
	for _, tc := range ok {
		if got, err := CheckAttachment(tc.name, tc.body); err != nil || got != tc.want {
			t.Errorf("%s: %q, %v; want %q", tc.name, got, err, tc.want)
		}
	}
	bad := []struct {
		name string
		body []byte
	}{
		{"a.exe", []byte("MZ")}, {"a.html", []byte("<p>")}, {"a.zip", docx}, {"a.js", []byte("x")}, {"noext", []byte("x")},
		{"a.png", []byte("text")}, {"a.png", j.Bytes()}, {"a.pdf", p.Bytes()}, {"a.docx", xlsx}, {"a.docx", []byte("PK\x03\x04")},
		{"a.odt", ods}, {"a.odt", zipOf(t, map[string]string{"other": "x"})}, {"a.xlsx", docx},
		{"a.txt", []byte("a\x00b")}, {"a.txt", []byte{0xff, 0xfe}}, {"a.txt", p.Bytes()}, {"a.txt", nil},
	}
	for _, tc := range bad {
		if got, err := CheckAttachment(tc.name, tc.body); err == nil {
			t.Errorf("%s %q accepted as %q", tc.name, tc.body[:min(len(tc.body), 8)], got)
		}
	}
}

func TestThumbnail(t *testing.T) {
	var p, j, g, small bytes.Buffer
	_ = png.Encode(&p, testImage(1000, 400))
	_ = jpeg.Encode(&j, testImage(300, 900), nil)
	_ = gif.Encode(&g, testImage(500, 500), nil)
	_ = png.Encode(&small, testImage(40, 30))
	for _, tc := range []struct {
		ct   string
		body []byte
		w, h int
	}{
		{"image/png", p.Bytes(), 256, 102},
		{"image/jpeg", j.Bytes(), 85, 256},
		{"image/gif", g.Bytes(), 128, 128}, // 256 would pass 64 KiB for this noisy picture
		{"image/png", small.Bytes(), 40, 30},
	} {
		th := Thumbnail(tc.ct, tc.body)
		if th == nil || len(th) > maxThumbBytes {
			t.Fatalf("%s: %d bytes", tc.ct, len(th))
		}
		cfg, err := png.DecodeConfig(bytes.NewReader(th))
		if err != nil || cfg.Width != tc.w || cfg.Height != tc.h {
			t.Errorf("%s: %v %v, want %dx%d", tc.ct, cfg, err, tc.w, tc.h)
		}
	}
	// No thumbnail for a type without a decoder, a broken file or a huge
	// picture; a header that claims 30,000 x 30,000 is refused before any
	// pixel is decoded.
	if Thumbnail("image/webp", []byte("RIFF....WEBP")) != nil || Thumbnail("application/pdf", p.Bytes()) != nil ||
		Thumbnail("image/png", []byte("not a png")) != nil || Thumbnail("image/png", p.Bytes()[:60]) != nil {
		t.Error("a thumbnail was made of something that has none")
	}
	huge := append([]byte{}, p.Bytes()[:24]...)
	huge = append(huge, 0, 0, 0x75, 0x30, 0, 0, 0x75, 0x30)
	huge = append(huge, p.Bytes()[32:]...)
	if Thumbnail("image/png", huge) != nil {
		t.Error("a thumbnail was made of a 900-megapixel picture")
	}
	if !Previewable("image/webp") || Previewable("image/svg+xml") || Previewable("application/pdf") {
		t.Error("Previewable")
	}
}

func TestParseSubject(t *testing.T) {
	for _, s := range []string{"", "asset", "contact:00000000-0000-4000-8000-000000000000", "asset:nope", "site:"} {
		if _, _, err := ParseSubject(s); err == nil {
			t.Errorf("ParseSubject(%q) accepted", s)
		}
	}
	if k, _, err := ParseSubject("device:00000000-0000-4000-8000-000000000003"); err != nil || k != SubjectDevice {
		t.Errorf("a device is a subject: %s %v", k, err)
	}
	if k, _, err := ParseSubject("page:00000000-0000-4000-8000-000000000002"); err != nil || k != SubjectPage {
		t.Errorf("a page is a subject: %s %v", k, err)
	}
	k, id, err := ParseSubject("organization:00000000-0000-4000-8000-000000000001")
	if err != nil || k != SubjectOrganization || id.String() != "00000000-0000-4000-8000-000000000001" {
		t.Errorf("ParseSubject = %s %s %v", k, id, err)
	}
}

func idN(n byte) uuid.UUID { return uuid.UUID{15: n} }

func TestSlots(t *testing.T) {
	s := newSlots(3, 2)
	a, b := idN(1), idN(2)
	r1, ok1 := s.take(a)
	r2, ok2 := s.take(a)
	_, ok3 := s.take(a)
	r4, ok4 := s.take(b)
	_, ok5 := s.take(b)
	if !ok1 || !ok2 || ok3 || !ok4 || ok5 {
		t.Fatalf("take: %v %v %v %v %v", ok1, ok2, ok3, ok4, ok5)
	}
	r1()
	r1()
	if _, ok := s.take(a); !ok {
		t.Error("no slot after a release")
	}
	r2()
	r4()
	if s.active != 1 || len(s.people) != 1 {
		t.Errorf("active %d, people %d", s.active, len(s.people))
	}
}
