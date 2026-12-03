package docs

import (
	"archive/zip"
	"bytes"
	"errors"
	"image"
	"image/draw"
	"image/gif"
	"image/jpeg"
	"image/png"
	"net/http"
	"net/url"
	"path"
	"strings"
	"sync"
	"unicode/utf8"
)

// Attachment limits (ADR-0066, "Attachments and diagrams").
const (
	// MaxAttachmentSize is the largest file, in bytes.
	MaxAttachmentSize = 25 << 20
	// ChunkSize is how much of a file one chunk row holds.
	ChunkSize = 1 << 20
	// MaxNameBytes is the longest file name the console may send.
	MaxNameBytes = 255

	maxThumbPixels = 24_000_000
	thumbSide      = 256
	maxThumbBytes  = 64 << 10
)

// attachmentType is what the allow-list knows of an extension.
type attachmentType struct {
	// contentType is the type stored and shown.
	contentType string
	// check refuses bytes that contradict the extension.
	check func(b []byte) bool
}

// attachmentTypes is the allow-list, by lower-case extension. Not
// executables, scripts, HTML or archives: an archive can carry any of those
// and there is no malware scanner to look inside.
var attachmentTypes = map[string]attachmentType{
	"pdf":  {"application/pdf", func(b []byte) bool { return bytes.HasPrefix(b, []byte("%PDF-")) }},
	"png":  {"image/png", sniffs("image/png")},
	"jpg":  {"image/jpeg", sniffs("image/jpeg")},
	"jpeg": {"image/jpeg", sniffs("image/jpeg")},
	"gif":  {"image/gif", sniffs("image/gif")},
	"webp": {"image/webp", sniffs("image/webp")},
	"docx": {"application/vnd.openxmlformats-officedocument.wordprocessingml.document", zipHolds("word/")},
	"xlsx": {"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", zipHolds("xl/")},
	"pptx": {"application/vnd.openxmlformats-officedocument.presentationml.presentation", zipHolds("ppt/")},
	"vsdx": {"application/vnd.ms-visio.drawing", zipHolds("visio/")},
	"odt":  {"application/vnd.oasis.opendocument.text", zipMimetype("application/vnd.oasis.opendocument.text")},
	"ods":  {"application/vnd.oasis.opendocument.spreadsheet", zipMimetype("application/vnd.oasis.opendocument.spreadsheet")},
	"odp":  {"application/vnd.oasis.opendocument.presentation", zipMimetype("application/vnd.oasis.opendocument.presentation")},
}

func init() {
	for ext, ct := range map[string]string{
		"txt": "text/plain", "csv": "text/csv", "md": "text/markdown", "markdown": "text/markdown", "log": "text/plain",
		"json": "application/json", "xml": "application/xml", "yaml": "application/yaml", "yml": "application/yaml",
		"conf": "text/plain", "cfg": "text/plain", "ini": "text/plain", "drawio": "application/vnd.jgraph.mxfile",
		"svg": "image/svg+xml",
	} {
		attachmentTypes[ext] = attachmentType{ct, isText}
	}
}

// sniffs accepts bytes that net/http's sniffing takes for want.
func sniffs(want string) func([]byte) bool {
	return func(b []byte) bool { return http.DetectContentType(b) == want }
}

// isText accepts valid UTF-8 without NUL bytes whose sniffed type is any
// text one: a Markdown file that opens with an HTML comment sniffs as
// text/html, which is no reason to refuse it, since nothing is ever served
// as HTML.
func isText(b []byte) bool {
	return utf8.Valid(b) && !bytes.ContainsRune(b, 0) && strings.HasPrefix(http.DetectContentType(b), "text/")
}

func openZip(b []byte) *zip.Reader {
	zr, err := zip.NewReader(bytes.NewReader(b), int64(len(b)))
	if err != nil {
		return nil
	}
	return zr
}

// zipHolds accepts a ZIP with an entry under prefix and a content-types
// part, as the Office formats have.
func zipHolds(prefix string) func([]byte) bool {
	return func(b []byte) bool {
		zr := openZip(b)
		if zr == nil {
			return false
		}
		var content, inside bool
		for _, f := range zr.File {
			content = content || f.Name == "[Content_Types].xml"
			inside = inside || strings.HasPrefix(f.Name, prefix)
		}
		return content && inside
	}
}

// zipMimetype accepts an OpenDocument ZIP whose "mimetype" entry is want.
func zipMimetype(want string) func([]byte) bool {
	return func(b []byte) bool {
		zr := openZip(b)
		if zr == nil {
			return false
		}
		for _, f := range zr.File {
			if f.Name != "mimetype" || f.UncompressedSize64 > 256 {
				continue
			}
			rc, err := f.Open()
			if err != nil {
				return false
			}
			buf := make([]byte, 256)
			n, _ := rc.Read(buf)
			_ = rc.Close()
			return strings.TrimSpace(string(buf[:n])) == want
		}
		return false
	}
}

// CleanFileName decodes the name the console sent (percent-encoded UTF-8
// in X-File-Name) and cleans it: refused when it is not valid UTF-8 or is
// longer than 255 bytes; path segments before the last / or \ removed,
// control characters removed, leading dots and spaces and trailing dots and spaces
// removed, and an empty result made "attachment".
func CleanFileName(raw string) (string, error) {
	s, err := url.PathUnescape(raw)
	if err != nil || !utf8.ValidString(s) {
		return "", errors.New("the file name is not valid UTF-8")
	}
	if len(s) > MaxNameBytes {
		return "", errors.New("the file name is longer than 255 bytes")
	}
	if i := strings.LastIndexAny(s, `/\`); i >= 0 {
		s = s[i+1:]
	}
	s = strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f || (r >= 0x80 && r < 0xa0) {
			return -1
		}
		return r
	}, s)
	s = strings.TrimRight(strings.TrimLeft(s, ". "), ". ")
	if s == "" {
		return "attachment", nil
	}
	return s, nil
}

// CheckAttachment checks a file's extension and then its bytes against the
// allow-list, and returns the content type to store.
func CheckAttachment(name string, body []byte) (string, error) {
	ext := strings.ToLower(strings.TrimPrefix(path.Ext(name), "."))
	t, ok := attachmentTypes[ext]
	if !ok {
		return "", errors.New("this kind of file is not allowed: pictures, PDF, Office and OpenDocument files, diagrams and plain text are")
	}
	if len(body) == 0 {
		return "", errors.New("the file is empty")
	}
	if !t.check(body) {
		return "", errors.New("the file's contents do not match its ending ." + ext)
	}
	return t.contentType, nil
}

// Previewable reports whether a stored content type is a picture a page
// may show as itself.
func Previewable(contentType string) bool {
	switch contentType {
	case "image/png", "image/jpeg", "image/gif", "image/webp":
		return true
	}
	return false
}

// thumbMu keeps one decode at a time per process, so that at most about
// 100 MB of decoded pixels are held.
var thumbMu sync.Mutex

// Thumbnail makes a PNG of at most 256 pixels on the longer side and
// 64 KiB from a PNG, JPEG or GIF (its first frame), or nil when there is
// none to make: another type, an image over 24 megapixels, or a picture
// that cannot be decoded.
func Thumbnail(contentType string, body []byte) []byte {
	switch contentType {
	case "image/png", "image/jpeg", "image/gif":
	default:
		return nil
	}
	cfg, _, err := image.DecodeConfig(bytes.NewReader(body))
	if err != nil || cfg.Width <= 0 || cfg.Height <= 0 || cfg.Width*cfg.Height > maxThumbPixels {
		return nil
	}
	thumbMu.Lock()
	defer thumbMu.Unlock()
	var img image.Image
	switch contentType {
	case "image/png":
		img, err = png.Decode(bytes.NewReader(body))
	case "image/jpeg":
		img, err = jpeg.Decode(bytes.NewReader(body))
	default:
		img, err = gif.Decode(bytes.NewReader(body))
	}
	if err != nil {
		return nil
	}
	for side := thumbSide; side >= 64; side /= 2 {
		var out bytes.Buffer
		if err := png.Encode(&out, scale(img, side)); err == nil && out.Len() <= maxThumbBytes {
			return out.Bytes()
		}
	}
	return nil
}

// scale shrinks img so that its longer side is at most side, averaging the
// source pixels each new pixel covers; a smaller picture is kept as it is.
func scale(img image.Image, side int) image.Image {
	b := img.Bounds()
	w, h := b.Dx(), b.Dy()
	if w <= side && h <= side {
		dst := image.NewNRGBA(image.Rect(0, 0, w, h))
		draw.Draw(dst, dst.Bounds(), img, b.Min, draw.Src)
		return dst
	}
	nw, nh := side, side
	if w > h {
		nh = max(1, h*side/w)
	} else {
		nw = max(1, w*side/h)
	}
	dst := image.NewNRGBA(image.Rect(0, 0, nw, nh))
	for y := range nh {
		y0, y1 := b.Min.Y+y*h/nh, b.Min.Y+(y+1)*h/nh
		if y1 <= y0 {
			y1 = y0 + 1
		}
		for x := range nw {
			x0, x1 := b.Min.X+x*w/nw, b.Min.X+(x+1)*w/nw
			if x1 <= x0 {
				x1 = x0 + 1
			}
			var r, g, bl, a, n uint64
			for yy := y0; yy < y1; yy++ {
				for xx := x0; xx < x1; xx++ {
					pr, pg, pb, pa := img.At(xx, yy).RGBA()
					r, g, bl, a, n = r+uint64(pr), g+uint64(pg), bl+uint64(pb), a+uint64(pa), n+1
				}
			}
			if a == 0 {
				continue
			}
			// RGBA() is premultiplied; NRGBA is not.
			i := dst.PixOffset(x, y)
			dst.Pix[i], dst.Pix[i+1], dst.Pix[i+2], dst.Pix[i+3] =
				uint8(r*255/a), uint8(g*255/a), uint8(bl*255/a), uint8(a/n>>8) //nolint:gosec // each value is scaled to at most 255
		}
	}
	return dst
}
