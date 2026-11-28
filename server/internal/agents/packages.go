package agents

import (
	"io"
	"io/fs"
	"regexp"
	"strings"
)

// Package is an agent package the server hands out beside the builds
// (ADR-0056): the RPM, found by its file name in the builds directory.
type Package struct {
	// Kind is "rpm".
	Kind string `json:"kind"`
	// Arch is the package's architecture, as rpm names it (x86_64, aarch64).
	Arch   string `json:"arch"`
	File   string `json:"file"`
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
	// Version is the package's version, the release's with a tilde before
	// a candidate's or an edge build's suffix.
	Version string `json:"version"`
	// Edge says it comes from an edge build, whose RPMs are not signed.
	Edge bool `json:"edge"`
}

var rpmFile = regexp.MustCompile(`^easyrmm-agent-([0-9][0-9A-Za-z.+_~]{0,63})-1\.(x86_64|aarch64)\.rpm$`)

// loadPackages records the agent packages among the directory's files.
func (b *Builds) loadPackages(names []string) error {
	for _, name := range names {
		m := rpmFile.FindStringSubmatch(name)
		if m == nil {
			continue
		}
		item, err := b.describe(name)
		if err != nil {
			return err
		}
		b.packages = append(b.packages, Package{
			Kind: "rpm", Arch: m[2], File: name, Size: item.Size, SHA256: item.SHA256, Version: m[1],
			Edge: strings.Contains(m[1], "edge"),
		})
	}
	return nil
}

// Packages returns the agent packages the server serves.
func (b *Builds) Packages() []Package { return append([]Package{}, b.packages...) }

// OpenPackage opens an agent package served for reading.
func (b *Builds) OpenPackage(file string) (io.ReadSeekCloser, Package, error) {
	for _, p := range b.packages {
		if p.File == file {
			f, err := b.root.Open(file)
			return f, p, err
		}
	}
	return nil, Package{}, fs.ErrNotExist
}
