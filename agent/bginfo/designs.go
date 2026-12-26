package bginfo

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"image"
	_ "image/jpeg" // uploaded pictures are PNG or JPEG
	_ "image/png"
	"log/slog"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/wallpaperdesign"
)

// The organization's wallpaper design (ADR-0142). The document and its
// pictures are fetched from the server once, kept in the picture folder
// (which has ADR-0111's protected DACL) and checked against their SHA-256
// every time they are read from there. Anything that goes wrong gives the
// built-in picture.

// Fetcher reads a design from the server; the agent's client does.
type Fetcher interface {
	WallpaperDesign(ctx context.Context, id string) ([]byte, error)
	WallpaperAsset(ctx context.Context, sha string) ([]byte, error)
}

// Loaded is a design ready to draw.
type Loaded struct {
	Design *wallpaperdesign.Design
	Assets map[string]image.Image
}

const (
	fetchTimeout = 30 * time.Second
	fetchRetry   = time.Minute
)

// Designs keeps the current design. It never makes its caller wait: what is
// not cached is fetched in the background.
type Designs struct {
	Fetch Fetcher
	// Dir is the folder the files are kept under.
	Dir func() (string, error)
	Log *slog.Logger
	// Ready is called when a background fetch ended, so that the picture is
	// looked at again.
	Ready func()
	Now   func() time.Time

	mu       sync.Mutex
	hash     string
	loaded   *Loaded
	fetching bool
	failed   time.Time
}

// Get returns the design a reference names. done is false while the first
// fetch of it is still running: the caller then waits to draw. A nil design
// with done true is the built-in picture.
func (d *Designs) Get(ref *agentproto.WallpaperDesignRef) (l *Loaded, done bool) {
	if d == nil || ref == nil {
		return nil, true
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	now := time.Now
	if d.Now != nil {
		now = d.Now
	}
	if d.hash != ref.Hash {
		d.hash, d.loaded, d.failed, d.fetching = ref.Hash, nil, time.Time{}, false
	}
	if d.loaded != nil {
		return d.loaded, true
	}
	dir, err := d.folder()
	if err != nil {
		return nil, true
	}
	if l, err := load(dir, ref.Hash, nil); err == nil {
		d.loaded = l
		return l, true
	}
	retrying := !d.failed.IsZero()
	if !d.fetching && (!retrying || now().Sub(d.failed) >= fetchRetry) {
		d.fetching = true
		go d.fetch(dir, *ref, now)
	}
	// A retry after a failure draws the built-in picture meanwhile.
	return nil, retrying
}

// Release lets go of the decoded pictures, which are large; the next session
// reads them from disk again.
func (d *Designs) Release() {
	if d == nil {
		return
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	d.loaded = nil
}

func (d *Designs) folder() (string, error) {
	dir, err := d.Dir()
	if err != nil {
		return "", err
	}
	dir = filepath.Join(dir, "designs")
	return dir, os.MkdirAll(dir, 0o755) //nolint:gosec // the picture folder's DACL, inherited, decides who may read
}

func (d *Designs) fetch(dir string, ref agentproto.WallpaperDesignRef, now func() time.Time) {
	ctx, cancel := context.WithTimeout(context.Background(), fetchTimeout)
	defer cancel()
	l, err := load(dir, ref.Hash, func(name, hash string) ([]byte, error) {
		var b []byte
		var err error
		if strings.HasSuffix(name, ".json") {
			b, err = d.Fetch.WallpaperDesign(ctx, ref.ID)
		} else {
			b, err = d.Fetch.WallpaperAsset(ctx, hash)
		}
		if err != nil {
			return nil, err
		}
		if wallpaperdesign.Hash(b) != hash {
			return nil, errors.New("what the server sent does not match its SHA-256")
		}
		tmp := filepath.Join(dir, name+".tmp")
		if err := os.WriteFile(tmp, b, 0o644); err != nil { //nolint:gosec // the user's own process may read the picture folder
			return nil, err
		}
		return b, os.Rename(tmp, filepath.Join(dir, name))
	})
	d.mu.Lock()
	if d.hash == ref.Hash {
		d.fetching = false
		if err != nil {
			d.failed = now()
		} else {
			d.loaded = l
			prune(dir, ref.Hash, l.Design)
		}
	}
	d.mu.Unlock()
	if err != nil && d.Log != nil {
		d.Log.Warn("session wallpaper: the design could not be read; drawing the built-in picture", "error", err)
	}
	if d.Ready != nil {
		d.Ready()
	}
}

// cacheName is the only form of a file name in the design cache: a SHA-256 in hex, then ".json" for a design or ".img" for a picture.
var cacheName = regexp.MustCompile(`^[0-9a-f]{64}\.(json|img)$`)

// load reads a design and its pictures from dir. A file that is missing or
// does not match its SHA-256 is asked of get, when there is one.
func load(dir, hash string, get func(name, hash string) ([]byte, error)) (*Loaded, error) {
	read := func(name, hash string, limit int64) ([]byte, error) {
		// A cache file is named by its SHA-256 alone: nothing the server sends can name another path.
		if !cacheName.MatchString(name) {
			return nil, fmt.Errorf("not a design file name: %q", name)
		}
		path := filepath.Join(dir, name)
		if st, err := os.Stat(path); err == nil && st.Size() <= limit {
			if b, err := os.ReadFile(path); err == nil && wallpaperdesign.Hash(b) == hash { //nolint:gosec // the agent's own cache, named by a checked hash
				return b, nil
			}
		}
		if get == nil {
			return nil, os.ErrNotExist
		}
		return get(name, hash)
	}
	b, err := read(hash+".json", hash, wallpaperdesign.MaxDocument)
	if err != nil {
		return nil, err
	}
	design, err := wallpaperdesign.Parse(b)
	if err != nil {
		return nil, err
	}
	l := &Loaded{Design: design, Assets: map[string]image.Image{}}
	for _, sha := range design.Assets() {
		b, err := read(sha+".img", sha, wallpaperdesign.MaxAssetBytes)
		if err != nil {
			return nil, err
		}
		cfg, _, err := image.DecodeConfig(bytes.NewReader(b))
		if err != nil || cfg.Width > wallpaperdesign.MaxAssetPixels || cfg.Height > wallpaperdesign.MaxAssetPixels {
			return nil, errors.New("a picture of the design cannot be used")
		}
		if l.Assets[sha], _, err = image.Decode(bytes.NewReader(b)); err != nil {
			return nil, err
		}
	}
	return l, nil
}

// prune removes cached files the current design does not use.
func prune(dir, hash string, design *wallpaperdesign.Design) {
	keep := map[string]bool{hash + ".json": true}
	for _, sha := range design.Assets() {
		keep[sha+".img"] = true
	}
	files, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	for _, f := range files {
		if !keep[f.Name()] {
			_ = os.Remove(filepath.Join(dir, f.Name()))
		}
	}
}
