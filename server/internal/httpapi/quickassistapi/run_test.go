package quickassistapi

import (
	"bytes"
	"strings"
	"testing"
)

func TestRunScriptChecksTheHash(t *testing.T) {
	var b bytes.Buffer
	d := runData{Base: "https://rmm.example/qa/qal_x", AMD64: program{SHA256: "aa11", Size: 100}, ARM64: program{SHA256: "bb22", Size: 200}}
	if err := runTmpl.Execute(&b, d); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"#!/bin/sh", "want='aa11'; size='100'", "want='bb22'; size='200'", "https://rmm.example/qa/qal_x", "sha256sum", "trap 'rm -rf"} {
		if !strings.Contains(b.String(), want) {
			t.Errorf("script lacks %q", want)
		}
	}
	if strings.Contains(b.String(), "&amp;") {
		t.Error("the script was HTML-escaped")
	}
}

func TestPageShowsHashes(t *testing.T) {
	var b bytes.Buffer
	err := pageTmpl.Execute(&b, pageData{OK: true, Organization: "Acme", Path: "/qa/x", Programs: []program{{Label: "Windows amd64", SHA256: "deadbeef", Size: 5}}})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(b.String(), "deadbeef") || !strings.Contains(b.String(), "Windows amd64") {
		t.Error("the page does not show the SHA-256")
	}
}
