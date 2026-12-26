package bginfo

import (
	"bytes"
	"encoding/binary"
	"image/color"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestLines(t *testing.T) {
	l := Info{Hostname: "PC1", Addresses: []string{"10.0.0.2", "10.0.0.3"}, OS: "Windows 11", Sessions: 2}.Lines()
	if len(l) != 4 || l[1][1] != "10.0.0.2, 10.0.0.3" || l[3][1] != "a technician (and others)" {
		t.Fatalf("%v", l)
	}
	if got := (Info{Technician: "Ann", Sessions: 1}).Lines(); len(got) != 1 || got[0][1] != "Ann" {
		t.Fatalf("%v", got)
	}
	if len((Info{}).Lines()) != 0 {
		t.Fatal("an empty Info has no lines")
	}
}

func TestRenderSizeAndPanel(t *testing.T) {
	img := Render(1920, 1080, Info{Hostname: "PC1", OS: "Windows 11", Technician: "Ann", Sessions: 1, Organization: strings.Repeat("Long Name ", 30)})
	if b := img.Bounds(); b.Dx() != 1920 || b.Dy() != 1080 {
		t.Fatalf("size %v", b)
	}
	if img.At(5, 1075) != (color.RGBA{0x1b, 0x1f, 0x2a, 0xff}) {
		t.Fatal("background")
	}
	// Some pixel in the panel area carries the text color.
	found := false
	for y := 20; y < 400 && !found; y++ {
		for x := 960; x < 1920; x++ {
			if img.RGBAAt(x, y) == textColor {
				found = true
				break
			}
		}
	}
	if !found {
		t.Fatal("no text drawn")
	}
	if small := Render(10, 10, Info{Hostname: "x"}); small.Bounds().Dx() != MinSize {
		t.Fatal("minimum size")
	}
	if empty := Render(800, 600, Info{}); empty.Bounds().Dx() != 800 {
		t.Fatal("empty info")
	}
}

func TestWriteBMP(t *testing.T) {
	img := Render(321, 322, Info{Hostname: "PC1"}) // a width that needs row padding
	var buf bytes.Buffer
	if err := WriteBMP(&buf, img); err != nil {
		t.Fatal(err)
	}
	b := buf.Bytes()
	stride := (321*3 + 3) &^ 3
	if string(b[:2]) != "BM" || len(b) != 54+stride*322 {
		t.Fatalf("len %d", len(b))
	}
	if binary.LittleEndian.Uint32(b[18:]) != 321 || binary.LittleEndian.Uint32(b[22:]) != 322 || b[28] != 24 {
		t.Fatal("header")
	}
	// BMP stores BGR: the first pixel of the last row in the file is the top-left.
	if b[54] != 0x2a || b[55] != 0x1f || b[56] != 0x1b {
		t.Fatalf("pixel %v", b[54:57])
	}
	if err := WriteBMP(errWriter{}, img); err == nil {
		t.Fatal("write error")
	}
}

type errWriter struct{}

func (errWriter) Write([]byte) (int, error) { return 0, bytes.ErrTooLarge }

func TestWrapAndUptime(t *testing.T) {
	got := wrap("aaa bbb ccc ddd", 7)
	if len(got) < 2 || strings.Join(got, " ") != "aaa bbb ccc ddd" {
		t.Fatalf("%q", got)
	}
	if got := wrap(strings.Repeat("x", 25), 10); len(got) != 3 {
		t.Fatalf("%q", got)
	}
	for in, want := range map[time.Duration]string{0: "", 5 * time.Minute: "5 min", 3*time.Hour + 4*time.Minute: "3 h 4 min", 52 * time.Hour: "2 d 4 h"} {
		if agentproto.FormatUptime(in) != want {
			t.Fatalf("%v -> %q", in, agentproto.FormatUptime(in))
		}
	}
	if HostInfo("X").OS != "X" {
		t.Fatal("host info")
	}
}
