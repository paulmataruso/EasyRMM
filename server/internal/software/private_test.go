package software

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

func TestInstallerType(t *testing.T) {
	for name, want := range map[string]string{
		"app.msi": "msi", "Setup.EXE": "exe", "a_1.0_amd64.deb": "deb", "a-1.0.x86_64.rpm": "rpm",
		"script.sh": "", "archive.zip": "", "noext": "", "evil.msi.txt": "", "": "",
	} {
		if got := InstallerType(name); got != want {
			t.Errorf("InstallerType(%q) = %q, want %q", name, got, want)
		}
	}
}

func TestHasSignature(t *testing.T) {
	ole := []byte{0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, 0}
	cases := []struct {
		kind string
		head []byte
		want bool
	}{
		{"msi", ole, true},
		{"msi", []byte("MZ"), false},
		{"exe", []byte("MZ\x90\x00"), true},
		{"exe", []byte("#!/bin/sh"), false},
		{"deb", []byte("!<arch>\ndebian-binary"), true},
		{"deb", []byte("PK\x03\x04"), false},
		{"rpm", []byte{0xED, 0xAB, 0xEE, 0xDB, 3}, true},
		{"rpm", []byte{}, false},
		{"sh", []byte("#!"), false},
	}
	for _, c := range cases {
		if got := HasSignature(c.kind, c.head); got != c.want {
			t.Errorf("HasSignature(%q, %q) = %v, want %v", c.kind, c.head, got, c.want)
		}
	}
}

func TestStoreStream(t *testing.T) {
	body := append([]byte("!<arch>\n"), bytes.Repeat([]byte("x"), 1000)...)
	sum := sha256.Sum256(body)

	var dst bytes.Buffer
	size, got, err := storeStream(&dst, bytes.NewReader(body), "deb", 2000)
	if err != nil || size != int64(len(body)) || got != hex.EncodeToString(sum[:]) || !bytes.Equal(dst.Bytes(), body) {
		t.Fatalf("size %d, sum %s, err %v", size, got, err)
	}

	// Exactly the limit passes; one byte more does not.
	if _, _, err := storeStream(&bytes.Buffer{}, bytes.NewReader(body), "deb", int64(len(body))); err != nil {
		t.Errorf("a file of exactly the limit: %v", err)
	}
	if _, _, err := storeStream(&bytes.Buffer{}, bytes.NewReader(body), "deb", int64(len(body))-1); !errors.Is(err, ErrPackageTooLarge) {
		t.Errorf("a file over the limit: %v", err)
	}

	// The wrong kind of file, and one too short to tell.
	for name, in := range map[string][]byte{"wrong": []byte("MZ and more bytes"), "short": []byte("!<"), "empty": nil} {
		_, _, err := storeStream(&bytes.Buffer{}, bytes.NewReader(in), "deb", 2000)
		var ae *apperr.Error
		if !errors.As(err, &ae) {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestPackageMetaCheck(t *testing.T) {
	good := PackageMeta{Filename: "agent.msi", Name: "Acme Agent", Identifier: "Acme Agent (x64)", Version: "1.2.3",
		SHA256: strings.ToUpper(strings.Repeat("ab", 32))}
	kind, err := good.check()
	if err != nil || kind != "msi" || good.SHA256 != strings.Repeat("ab", 32) {
		t.Fatalf("kind %q, sha %q, err %v", kind, good.SHA256, err)
	}
	bad := map[string]func(*PackageMeta){
		"extension":  func(m *PackageMeta) { m.Filename = "agent.zip" },
		"no name":    func(m *PackageMeta) { m.Name = " " },
		"long name":  func(m *PackageMeta) { m.Name = strings.Repeat("n", 201) },
		"identifier": func(m *PackageMeta) { m.Identifier = "-rf" },
		"shell":      func(m *PackageMeta) { m.Identifier = "a;b" },
		"version":    func(m *PackageMeta) { m.Version = "1 2" },
		"notes":      func(m *PackageMeta) { m.Notes = strings.Repeat("n", 4001) },
		"sha":        func(m *PackageMeta) { m.SHA256 = "xyz" },
		"short sha":  func(m *PackageMeta) { m.SHA256 = "abcd" },
	}
	for name, mut := range bad {
		m := good
		m.SHA256 = ""
		mut(&m)
		if _, err := m.check(); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
}

func TestResolveStaysInside(t *testing.T) {
	s := &Service{}
	if _, err := s.resolve("a/b"); err == nil {
		t.Error("resolve without a packages directory")
	}
	s.UsePackages("/data/packages")
	if p, err := s.resolve("org/id/package.deb"); err != nil || p != "/data/packages/org/id/package.deb" {
		t.Errorf("%q, %v", p, err)
	}
	for _, rel := range []string{"", "../x", "a/../../x", "/etc/passwd"} {
		if _, err := s.resolve(rel); err == nil {
			t.Errorf("resolve(%q) succeeded", rel)
		}
	}
}

// The Office Deployment Tool flag is for an .exe only.
func TestPackageMetaOfficeODT(t *testing.T) {
	ok := PackageMeta{Filename: "officedeploymenttool_1.exe", Name: "ODT", Identifier: "Office Deployment Tool", OfficeODT: true}
	if _, err := ok.check(); err != nil {
		t.Errorf("an .exe flagged as the tool: %v", err)
	}
	for _, name := range []string{"a.msi", "a.deb", "a.rpm"} {
		bad := ok
		bad.Filename = name
		_, err := bad.check()
		if e, isApp := apperr.As(err); !isApp || e.Fields["officeOdt"] == "" {
			t.Errorf("%s flagged as the tool: %v", name, err)
		}
	}
	if MaxODTSize >= MaxPackageSize {
		t.Errorf("the tools limit %d is not below a packages %d", MaxODTSize, MaxPackageSize)
	}
}
