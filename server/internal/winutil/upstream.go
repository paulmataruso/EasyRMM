// Package winutil is EasyRMM's native interface to the data of ChrisTitusTech/winutil (MIT), the Windows tweaks, toggles,
// optional features, fixes, bloatware list and application list people know from its window (ADR-0107).
//
// Nothing of upstream runs here and nothing is fetched when EasyRMM runs. The upstream data files at one release tag are
// vendored under upstream/ with their hashes (UPSTREAM.json), compiled into the server and read into one catalog
// (catalog.go). The console is drawn from that catalog; a request names keys, the server copies the entries out of the
// catalog into a job (request.go), and a PowerShell runner of EasyRMM's own (runner.ps1) applies, undoes or checks them
// on the computer, which is what upstream's headless mode cannot do. A weekly workflow vendors the newest release in a
// pull request; merging it is what pins it.
package winutil

import (
	"bytes"
	"crypto/sha256"
	"embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"path"
	"strings"
	"unicode/utf8"
)

//go:embed upstream
var upstreamFS embed.FS

// Upstream says which release the vendored files are.
type Upstream struct {
	Repo   string `json:"repo"`
	Tag    string `json:"tag"`
	Commit string `json:"commit"`
	// ReleaseSHA256 is the hash of the release's winutil.ps1, which EasyRMM never runs; it identifies what the data
	// files were taken from.
	ReleaseSHA256 string `json:"releaseSha256"`
	// Files maps a vendored file's name to its SHA-256.
	Files map[string]string `json:"files"`
}

// dataFiles are the upstream files the catalog reads.
var dataFiles = []string{"tweaks.json", "feature.json", "applications.json", "appx.json", "dns.json", "preset.json"}

// vendored is the vendored release, with its files read and checked.
type vendored struct {
	Upstream
	files map[string][]byte
}

// readVendored reads UPSTREAM.json and the files of its tag, and checks each file against its hash. A file that was
// edited by hand, or a hash that was not updated with it, is an error: the pinned data is exactly what was reviewed.
func readVendored(fsys fs.FS) (*vendored, error) {
	raw, err := fs.ReadFile(fsys, "upstream/UPSTREAM.json")
	if err != nil {
		return nil, fmt.Errorf("winutil: no UPSTREAM.json: %w", err)
	}
	v := &vendored{files: map[string][]byte{}}
	if err := json.Unmarshal(raw, &v.Upstream); err != nil {
		return nil, fmt.Errorf("winutil: UPSTREAM.json: %w", err)
	}
	if v.Tag == "" || strings.ContainsAny(v.Tag, `/\`) || len(v.Commit) != 40 || len(v.ReleaseSHA256) != 64 {
		return nil, errors.New("winutil: UPSTREAM.json lacks a tag, a commit or the release hash")
	}
	for _, name := range append(append([]string{}, dataFiles...), "LICENSE") {
		want, ok := v.Files[name]
		if !ok {
			return nil, fmt.Errorf("winutil: UPSTREAM.json does not list %s", name)
		}
		b, err := fs.ReadFile(fsys, path.Join("upstream", v.Tag, name))
		if err != nil {
			return nil, fmt.Errorf("winutil: %w", err)
		}
		sum := sha256.Sum256(b)
		if hex.EncodeToString(sum[:]) != want {
			return nil, fmt.Errorf("winutil: %s differs from the hash in UPSTREAM.json", name)
		}
		v.files[name] = b
	}
	// Nothing else may sit in the vendored directory: a file the hashes do not cover is not reviewed.
	entries, err := fs.ReadDir(fsys, path.Join("upstream", v.Tag))
	if err != nil {
		return nil, err
	}
	for _, e := range entries {
		if _, ok := v.Files[e.Name()]; !ok {
			return nil, fmt.Errorf("winutil: %s is in the vendored directory but not in UPSTREAM.json", e.Name())
		}
	}
	return v, nil
}

// lenientJSON turns upstream's JSON into strict JSON. Upstream writes its scripts as strings with raw line breaks and
// tabs in them, which PowerShell's ConvertFrom-Json accepts and Go's decoder does not; they are escaped here, inside
// strings only. A byte order mark is dropped.
func lenientJSON(b []byte) ([]byte, error) {
	b = bytes.TrimPrefix(b, []byte{0xEF, 0xBB, 0xBF})
	if !utf8.Valid(b) {
		return nil, errors.New("not UTF-8")
	}
	out := make([]byte, 0, len(b)+len(b)/20)
	inStr, esc := false, false
	for _, c := range b {
		switch {
		case !inStr:
			if c == '"' {
				inStr = true
			}
			out = append(out, c)
		case esc:
			esc = false
			out = append(out, c)
		case c == '\\':
			esc = true
			out = append(out, c)
		case c == '"':
			inStr = false
			out = append(out, c)
		case c == '\n':
			out = append(out, '\\', 'n')
		case c == '\r':
			out = append(out, '\\', 'r')
		case c == '\t':
			out = append(out, '\\', 't')
		case c < 0x20:
			out = append(out, fmt.Sprintf(`\u%04x`, c)...)
		default:
			out = append(out, c)
		}
	}
	if inStr {
		return nil, errors.New("a string is not closed")
	}
	return out, nil
}

// decodeFile reads one vendored file into v, keeping the order of its keys (the order upstream shows them in).
func (v *vendored) decodeFile(name string, into any) error {
	strict, err := lenientJSON(v.files[name])
	if err != nil {
		return fmt.Errorf("winutil: %s: %w", name, err)
	}
	if err := json.Unmarshal(strict, into); err != nil {
		return fmt.Errorf("winutil: %s: %w", name, err)
	}
	return nil
}

// keyOrder returns the top-level keys of a JSON object in file order.
func keyOrder(strict []byte) ([]string, error) {
	dec := json.NewDecoder(strings.NewReader(string(strict)))
	if t, err := dec.Token(); err != nil || t != json.Delim('{') {
		return nil, errors.New("not an object")
	}
	var keys []string
	for dec.More() {
		t, err := dec.Token()
		if err != nil {
			return nil, err
		}
		keys = append(keys, t.(string))
		var skip json.RawMessage
		if err := dec.Decode(&skip); err != nil {
			return nil, err
		}
	}
	return keys, nil
}
