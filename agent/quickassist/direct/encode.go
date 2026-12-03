// Package direct is the Quick Assist "Direct" engine's runner side (ADR-0095):
// it captures the user's screen, sends the changed parts as JPEG rectangles
// over a WebSocket the server relays, and injects the technician's keys and
// pointer events. It has no listener and starts no program.
//
// The capture and the injection are the platform's (Windows: GDI and DXGI
// desktop duplication, and SendInput); everything else here is portable and
// tested on every system.
package direct

import (
	"bytes"
	"image"
	"image/jpeg"
	"runtime"
	"sync"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
)

// Image is a captured picture: four bytes a pixel, blue first, as Windows
// gives them.
type Image struct {
	W, H, Stride int
	Pix          []byte
}

// NewImage makes an empty picture.
func NewImage(w, h int) *Image { return &Image{W: w, H: h, Stride: w * 4, Pix: make([]byte, w*h*4)} }

// Rect is a rectangle of a picture, in pixels.
type Rect struct{ X, Y, W, H int }

const (
	tile = 64
	// band is the tallest rectangle sent at once, so a whole screen is encoded
	// by several workers in parallel and the first picture is not waited on.
	band = 128
	// wholeIfOver is the share of the screen that changed above which the
	// whole screen is sent as bands: it is cheaper than many small ones.
	wholeIfOver = 0.6
)

// Tiler finds what changed between two pictures of a screen and encodes it.
type Tiler struct {
	prev    *Image
	Quality int
}

// NewTiler is a tiler with the given JPEG quality (20 to 90).
func NewTiler(quality int) *Tiler { return &Tiler{Quality: clampQuality(quality)} }

func clampQuality(q int) int {
	switch {
	case q == 0:
		return 60
	case q < 20:
		return 20
	case q > 90:
		return 90
	}
	return q
}

// Reset forgets the last picture: the next one is sent whole.
func (t *Tiler) Reset() { t.prev = nil }

// Dirty is the rectangles of img that differ from the last picture, whole
// bands when there is no last picture or much changed. It remembers img.
func (t *Tiler) Dirty(img *Image) []Rect {
	if t.prev == nil || t.prev.W != img.W || t.prev.H != img.H {
		t.prev = NewImage(img.W, img.H)
		copyImage(t.prev, img, Rect{0, 0, img.W, img.H})
		return bands(Rect{0, 0, img.W, img.H})
	}
	cols, rows := (img.W+tile-1)/tile, (img.H+tile-1)/tile
	dirty := make([]bool, cols*rows)
	n := 0
	for ty := range rows {
		for tx := range cols {
			r := tileRect(img, tx, ty)
			if !sameRect(t.prev, img, r) {
				dirty[ty*cols+tx] = true
				n++
			}
		}
	}
	if n == 0 {
		return nil
	}
	if float64(n) > wholeIfOver*float64(cols*rows) {
		copyImage(t.prev, img, Rect{0, 0, img.W, img.H})
		return bands(Rect{0, 0, img.W, img.H})
	}
	// Runs of dirty tiles along a row, merged down while the run is the same.
	var out []Rect
	open := map[[2]int]int{} // [x, w] of a run -> its index in out
	for ty := range rows {
		next := map[[2]int]int{}
		for tx := 0; tx < cols; {
			if !dirty[ty*cols+tx] {
				tx++
				continue
			}
			start := tx
			for tx < cols && dirty[ty*cols+tx] {
				tx++
			}
			x, w := start*tile, min(tx*tile, img.W)-start*tile
			y, h := ty*tile, min((ty+1)*tile, img.H)-ty*tile
			if i, ok := open[[2]int{x, w}]; ok && out[i].H < band {
				out[i].H += h
				next[[2]int{x, w}] = i
				continue
			}
			out = append(out, Rect{x, y, w, h})
			next[[2]int{x, w}] = len(out) - 1
		}
		open = next
	}
	for _, r := range out {
		copyImage(t.prev, img, r)
	}
	return out
}

func bands(r Rect) []Rect {
	var out []Rect
	for y := r.Y; y < r.Y+r.H; y += band {
		out = append(out, Rect{r.X, y, r.W, min(band, r.Y+r.H-y)})
	}
	return out
}

func tileRect(img *Image, tx, ty int) Rect {
	x, y := tx*tile, ty*tile
	return Rect{x, y, min(tile, img.W-x), min(tile, img.H-y)}
}

func sameRect(a, b *Image, r Rect) bool {
	for y := r.Y; y < r.Y+r.H; y++ {
		o := y*a.Stride + r.X*4
		if !bytes.Equal(a.Pix[o:o+r.W*4], b.Pix[y*b.Stride+r.X*4:y*b.Stride+r.X*4+r.W*4]) {
			return false
		}
	}
	return true
}

func copyImage(dst, src *Image, r Rect) {
	for y := r.Y; y < r.Y+r.H; y++ {
		copy(dst.Pix[y*dst.Stride+r.X*4:y*dst.Stride+(r.X+r.W)*4], src.Pix[y*src.Stride+r.X*4:y*src.Stride+(r.X+r.W)*4])
	}
}

// Encode makes the frame messages for rects of img, encoding them in
// parallel. The messages are in the order of rects.
func (t *Tiler) Encode(img *Image, monitor int, rects []Rect) ([][]byte, error) {
	out := make([][]byte, len(rects))
	errs := make([]error, len(rects))
	var wg sync.WaitGroup
	sem := make(chan struct{}, max(1, runtime.NumCPU()))
	for i, r := range rects {
		wg.Add(1)
		sem <- struct{}{}
		go func() {
			defer wg.Done()
			defer func() { <-sem }()
			out[i], errs[i] = encodeRect(img, monitor, r, t.Quality)
		}()
	}
	wg.Wait()
	for _, err := range errs {
		if err != nil {
			return nil, err
		}
	}
	return out, nil
}

func encodeRect(img *Image, monitor int, r Rect, quality int) ([]byte, error) {
	rgba := image.NewRGBA(image.Rect(0, 0, r.W, r.H))
	for y := range r.H {
		src := img.Pix[(r.Y+y)*img.Stride+r.X*4:]
		dst := rgba.Pix[y*rgba.Stride:]
		for x := range r.W {
			dst[x*4], dst[x*4+1], dst[x*4+2], dst[x*4+3] = src[x*4+2], src[x*4+1], src[x*4], 0xff
		}
	}
	var buf bytes.Buffer
	if err := jpeg.Encode(&buf, rgba, &jpeg.Options{Quality: quality}); err != nil {
		return nil, err
	}
	return qadirect.EncodeFrame(qadirect.Frame{Monitor: byte(monitor & 0xff), X: uint16(r.X), Y: uint16(r.Y), W: uint16(r.W), H: uint16(r.H), //nolint:gosec // within the 16384 a frame holds
		Codec: qadirect.CodecJPEG, Data: buf.Bytes()}), nil
}
