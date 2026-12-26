// Package bginfo shows the device's details on the console user's desktop
// while a technician has a remote desktop session open, and puts the user's
// own wallpaper back exactly afterwards (ADR-0111).
//
// The agent draws the picture itself. Sysinternals BGInfo is not used: its
// licence forbids redistribution, it keeps no undo, and it needs a download.
package bginfo

import (
	"encoding/binary"
	"image"
	"image/color"
	"image/draw"
	"io"
	"strings"
	"time"

	"golang.org/x/image/font"
	"golang.org/x/image/font/basicfont"
	"golang.org/x/image/math/fixed"
)

// Info is what the picture says. Empty values are left out.
type Info struct {
	Hostname     string
	Addresses    []string
	OS           string
	Uptime       string
	Organization string
	Site         string
	Technician   string
	Sessions     int
	// What only a designed wallpaper shows (ADR-0142): the session's user,
	// the machine's domain, and the serial number and model from the
	// server.
	User   string
	Domain string
	Serial string
	Model  string
}

// Lines returns the picture's text as label and value pairs, in order.
func (i Info) Lines() [][2]string {
	var out [][2]string
	add := func(label, v string) {
		if v = strings.TrimSpace(v); v != "" {
			out = append(out, [2]string{label, v})
		}
	}
	add("Host", i.Hostname)
	add("IP", strings.Join(i.Addresses, ", "))
	add("OS", i.OS)
	add("Uptime", i.Uptime)
	add("Organization", i.Organization)
	add("Site", i.Site)
	add("Remote session", i.technician())
	return out
}

func (i Info) technician() string {
	t := i.Technician
	if t == "" && i.Sessions > 0 {
		t = "a technician"
	}
	if i.Sessions > 1 && t != "" {
		t += " (and others)"
	}
	return t
}

// facts are the values of a design's fields.
func (i Info) facts(now time.Time) map[string]string {
	return map[string]string{
		"device.name": i.Hostname, "device.ip": strings.Join(i.Addresses, ", "), "device.os": i.OS, "device.uptime": i.Uptime,
		"device.user": i.User, "device.domain": i.Domain, "device.serial": i.Serial, "device.model": i.Model,
		"org.name": i.Organization, "site.name": i.Site, "technician.name": i.technician(), "date": now.Format("2006-01-02"),
	}
}

// Colors: light text with a dark outline pad, readable on any wallpaper.
var (
	background = color.RGBA{0x1b, 0x1f, 0x2a, 0xff}
	panelColor = color.RGBA{0x10, 0x13, 0x1a, 0xe0}
	labelColor = color.RGBA{0x8a, 0xa4, 0xc8, 0xff}
	textColor  = color.RGBA{0xf2, 0xf5, 0xfa, 0xff}
)

// MinSize is the smallest picture Render draws; a smaller screen is drawn
// at this size and scaled by Windows.
const MinSize = 320

// Render draws the picture for a screen of width by height pixels: the
// details in a panel at the top right, over a plain dark background. The
// text is scaled with the screen so that it reads at any resolution.
func Render(width, height int, info Info) *image.RGBA {
	width, height = max(width, MinSize), max(height, MinSize)
	img := image.NewRGBA(image.Rect(0, 0, width, height))
	draw.Draw(img, img.Bounds(), &image.Uniform{background}, image.Point{}, draw.Src)

	lines := info.Lines()
	if len(lines) == 0 {
		return img
	}
	scale := max(1, height/540) // 2 at 1080p, 4 at 4K
	face := basicfont.Face7x13
	cw, ch := face.Advance*scale, face.Height*scale
	pad := 12 * scale
	labelW := 0
	for _, l := range lines {
		labelW = max(labelW, len(l[0]))
	}
	labelW += 2
	maxChars := max(10, (width/2-2*pad)/cw-labelW)
	type row struct{ label, text string }
	var rows []row
	for _, l := range lines {
		for n, part := range wrap(l[1], maxChars) {
			label := ""
			if n == 0 {
				label = l[0]
			}
			rows = append(rows, row{label, part})
		}
	}
	textW := 0
	for _, r := range rows {
		textW = max(textW, len([]rune(r.text)))
	}
	panelW := (labelW+textW)*cw + 2*pad
	panelH := len(rows)*(ch+scale*2) + 2*pad
	margin := 24 * scale
	x0, y0 := max(0, width-panelW-margin), min(margin, max(0, height-panelH))
	draw.Draw(img, image.Rect(x0, y0, min(width, x0+panelW), min(height, y0+panelH)), &image.Uniform{panelColor}, image.Point{}, draw.Over)
	for n, r := range rows {
		y := y0 + pad + n*(ch+scale*2)
		drawText(img, face, scale, x0+pad, y, r.label, labelColor)
		drawText(img, face, scale, x0+pad+labelW*cw, y, r.text, textColor)
	}
	return img
}

// wrap breaks s into parts of at most n characters.
func wrap(s string, n int) []string {
	r := []rune(s)
	if len(r) <= n {
		return []string{s}
	}
	var out []string
	for len(r) > n {
		cut := n
		for i := n; i > n/2; i-- {
			if r[i] == ' ' || r[i] == ',' {
				cut = i + 1
				break
			}
		}
		out = append(out, strings.TrimSpace(string(r[:cut])))
		r = r[cut:]
	}
	return append(out, strings.TrimSpace(string(r)))
}

// drawText draws s at (x, y) with the bitmap face enlarged by scale: the
// text is drawn small, then each pixel becomes a scale by scale block.
func drawText(dst *image.RGBA, face *basicfont.Face, scale, x, y int, s string, c color.RGBA) {
	if s == "" {
		return
	}
	w, h := (len([]rune(s))+1)*face.Advance, face.Height
	small := image.NewAlpha(image.Rect(0, 0, w, h))
	d := font.Drawer{Dst: small, Src: image.Opaque, Face: face, Dot: fixed.P(0, face.Ascent)}
	d.DrawString(s)
	for py := 0; py < h; py++ {
		for px := 0; px < w; px++ {
			if small.AlphaAt(px, py).A == 0 {
				continue
			}
			r := image.Rect(x+px*scale, y+py*scale, x+(px+1)*scale, y+(py+1)*scale).Intersect(dst.Bounds())
			draw.Draw(dst, r, &image.Uniform{c}, image.Point{}, draw.Src)
		}
	}
}

// WriteBMP writes img as an uncompressed 24-bit bitmap, the format every
// Windows version takes for SPI_SETDESKWALLPAPER.
func WriteBMP(w io.Writer, img *image.RGBA) error {
	b := img.Bounds()
	width, height := b.Dx(), b.Dy()
	stride := (width*3 + 3) &^ 3
	size := 54 + stride*height
	hdr := make([]byte, 54)
	copy(hdr, "BM")
	binary.LittleEndian.PutUint32(hdr[2:], uint32(size)) //nolint:gosec // a screen's bitmap, far below 4 GiB
	binary.LittleEndian.PutUint32(hdr[10:], 54)
	binary.LittleEndian.PutUint32(hdr[14:], 40)
	binary.LittleEndian.PutUint32(hdr[18:], uint32(width))  //nolint:gosec // a screen's width
	binary.LittleEndian.PutUint32(hdr[22:], uint32(height)) //nolint:gosec // a screen's height
	binary.LittleEndian.PutUint16(hdr[26:], 1)
	binary.LittleEndian.PutUint16(hdr[28:], 24)
	binary.LittleEndian.PutUint32(hdr[34:], uint32(stride*height)) //nolint:gosec // a screen's bitmap
	if _, err := w.Write(hdr); err != nil {
		return err
	}
	row := make([]byte, stride)
	for y := height - 1; y >= 0; y-- { // bottom-up
		for x := 0; x < width; x++ {
			o := img.PixOffset(b.Min.X+x, b.Min.Y+y)
			row[x*3], row[x*3+1], row[x*3+2] = img.Pix[o+2], img.Pix[o+1], img.Pix[o]
		}
		if _, err := w.Write(row); err != nil {
			return err
		}
	}
	return nil
}
