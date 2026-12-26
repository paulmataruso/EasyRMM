package bginfo

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"image"
	"image/color"
	"image/png"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/wallpaperdesign"
)

type server struct {
	mu         sync.Mutex
	doc, pic   []byte
	err        error
	docs, pics int
	hold       chan struct{}
}

func (s *server) WallpaperDesign(context.Context, string) ([]byte, error) {
	if s.hold != nil {
		<-s.hold
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.docs++
	return s.doc, s.err
}

func (s *server) WallpaperAsset(context.Context, string) ([]byte, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.pics++
	return s.pic, s.err
}

// design is a red screen with one uploaded picture, and its reference.
func design(t *testing.T, background string) (*server, *agentproto.WallpaperDesignRef) {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, 4, 4))
	img.Set(0, 0, color.White)
	var pic bytes.Buffer
	if err := png.Encode(&pic, img); err != nil {
		t.Fatal(err)
	}
	doc, err := json.Marshal(&wallpaperdesign.Design{SchemaVersion: 1, Background: wallpaperdesign.Background{Color: background},
		Layers: []wallpaperdesign.Layer{{ID: "logo", Type: "image", Anchor: "center", Image: wallpaperdesign.Hash(pic.Bytes()), Width: 1, Opacity: 1}}})
	if err != nil {
		t.Fatal(err)
	}
	return &server{doc: doc, pic: pic.Bytes()},
		&agentproto.WallpaperDesignRef{ID: "11111111-1111-1111-1111-111111111111", Hash: wallpaperdesign.Hash(doc)}
}

func designs(s *server, dir string) (*Designs, chan struct{}) {
	ready := make(chan struct{}, 10)
	return &Designs{Fetch: s, Dir: func() (string, error) { return dir, nil }, Ready: func() { ready <- struct{}{} }}, ready
}

func wait(t *testing.T, ready chan struct{}) {
	t.Helper()
	select {
	case <-ready:
	case <-time.After(10 * time.Second):
		t.Fatal("the fetch did not end")
	}
}

// corner is the red of the top left pixel of the picture showing.
func corner(t *testing.T, path string) (r, g, b byte) {
	t.Helper()
	data, err := os.ReadFile(path) //nolint:gosec // a test's own file
	if err != nil {
		t.Fatal(err)
	}
	// BMP rows run bottom-up, BGR.
	stride := (1920*3 + 3) &^ 3
	o := 54 + stride*1079
	return data[o+2], data[o+1], data[o]
}

func TestADesignIsFetchedOnceThenDrawn(t *testing.T) {
	s, ref := design(t, "#ff0000")
	s.hold = make(chan struct{})
	r := newRig(t)
	d, ready := designs(s, r.f.dir)
	r.Designs = d
	p := session(1)
	p.Design = ref
	r.Answered(p)
	r.tick(time.Second)
	if len(r.f.sets) != 0 {
		t.Fatal("drawn before the design arrived")
	}
	close(s.hold)
	wait(t, ready)
	r.tick(time.Second)
	if red, g, b := corner(t, r.f.shown); red != 0xff || g != 0 || b != 0 {
		t.Fatalf("not the design: %d %d %d", red, g, b)
	}
	// Cached on disk: another agent start reads it without the server.
	again, _ := designs(&server{err: errors.New("offline")}, r.f.dir)
	if l, done := again.Get(ref); !done || l == nil || len(l.Assets) != 1 {
		t.Fatalf("not read from the cache: %v %v", l, done)
	}
	// A changed design is drawn during the session and the old files go.
	s2, ref2 := design(t, "#00ff00")
	s.mu.Lock()
	s.doc, s.pic = s2.doc, s2.pic
	s.mu.Unlock()
	p = session(1)
	p.Design = ref2
	r.Answered(p)
	r.tick(time.Second)
	wait(t, ready)
	r.tick(time.Second)
	if _, g, _ := corner(t, r.f.shown); g != 0xff {
		t.Fatal("the new design was not drawn")
	}
	if _, err := os.Stat(filepath.Join(r.f.dir, "designs", ref.Hash+".json")); err == nil {
		t.Fatal("the old design is still cached")
	}
	// Ending the session restores as ever.
	r.Answered(nil)
	r.tick(time.Second)
	r.tick(11 * time.Second)
	if r.f.shown != orig || d.loaded != nil {
		t.Fatal("not restored, or the pictures are still held")
	}
}

func TestAFailedFetchDrawsTheBuiltInPictureAndTriesAgain(t *testing.T) {
	s, ref := design(t, "#ff0000")
	s.err = errors.New("offline")
	r := newRig(t)
	d, ready := designs(s, r.f.dir)
	d.Now = func() time.Time { return r.now }
	r.Designs = d
	p := session(1)
	p.Design = ref
	r.Answered(p)
	r.tick(time.Second)
	wait(t, ready)
	r.tick(time.Second)
	if red, g, b := corner(t, r.f.shown); red != 0x1b || g != 0x1f || b != 0x2a {
		t.Fatalf("not the built-in picture: %d %d %d", red, g, b)
	}
	s.mu.Lock()
	s.err = nil
	s.mu.Unlock()
	r.tick(2 * time.Minute) // starts the retry
	wait(t, ready)
	r.tick(time.Second)
	if red, _, _ := corner(t, r.f.shown); red != 0xff {
		t.Fatal("the design was not drawn after the retry")
	}
}

func TestWhatTheServerSendsIsChecked(t *testing.T) {
	for name, breakIt := range map[string]func(*server, *agentproto.WallpaperDesignRef){
		"changed document": func(s *server, _ *agentproto.WallpaperDesignRef) { s.doc = append(s.doc, ' ') },
		"changed picture":  func(s *server, _ *agentproto.WallpaperDesignRef) { s.pic = []byte("other") },
		"unknown schema": func(s *server, r *agentproto.WallpaperDesignRef) {
			s.doc = []byte(`{"schemaVersion":9}`)
			r.Hash = wallpaperdesign.Hash(s.doc)
		},
	} {
		s, ref := design(t, "#ff0000")
		breakIt(s, ref)
		d, ready := designs(s, t.TempDir())
		if _, done := d.Get(ref); done {
			t.Fatalf("%s: done before the fetch", name)
		}
		wait(t, ready)
		if l, done := d.Get(ref); l != nil || !done {
			t.Fatalf("%s: was accepted", name)
		}
	}
	// No folder, no design.
	d := &Designs{Dir: func() (string, error) { return "", errors.New("no") }}
	if l, done := d.Get(&agentproto.WallpaperDesignRef{Hash: "x"}); l != nil || !done {
		t.Fatal("without a folder")
	}
	var none *Designs
	if _, done := none.Get(nil); !done {
		t.Fatal("no designs")
	}
}

func TestDesignFacts(t *testing.T) {
	f := Info{Hostname: "PC1", Addresses: []string{"a", "b"}, Sessions: 2, User: `D\u`, Serial: "S", Model: "M", Domain: "d"}.facts(time.Date(2026, 12, 26, 0, 0, 0, 0, time.UTC))
	if f["device.ip"] != "a, b" || f["technician.name"] != "a technician (and others)" || f["date"] != "2026-12-26" || f["device.user"] != `D\u` {
		t.Fatal(f)
	}
	for _, name := range wallpaperdesign.Fields {
		if _, ok := f[name]; !ok {
			t.Errorf("no value for %s", name)
		}
	}
}

func TestOnlyAHashNamesACacheFile(t *testing.T) {
	asked := false
	get := func(string, string) ([]byte, error) { asked = true; return nil, nil }
	for _, hash := range []string{"../../evil", "ABC", strings.Repeat("a", 63)} {
		if _, err := load(t.TempDir(), hash, get); err == nil {
			t.Fatalf("%q: loaded", hash)
		}
	}
	if asked {
		t.Fatal("a name that is not a SHA-256 was asked of the server")
	}
}
