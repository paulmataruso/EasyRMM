package easypatch

import "testing"

func TestCut(t *testing.T) {
	if got := cut("hello", 10); got != "hello" {
		t.Errorf("short = %q", got)
	}
	if got := cut("hello", 3); got != "hel" {
		t.Errorf("cut = %q", got)
	}
	if got := cut("hé", 2); got != "h" {
		t.Errorf("multibyte cut = %q", got)
	}
}

func TestConnRowViewNil(t *testing.T) {
	var r *connRow
	v := r.view()
	if v.Configured {
		t.Error("nil should not be configured")
	}
}

func TestImported(t *testing.T) {
	r := &connRow{importedURLs: []string{"https://ep.example.com"}}
	if !r.imported("https://ep.example.com") {
		t.Error("should match")
	}
	if r.imported("https://other.example.com") {
		t.Error("should not match")
	}
}

func TestSameServerWithImported(t *testing.T) {
	if !SameServer("https://ep.example.com", "https://ep.example.com:443") {
		t.Error("same with default port")
	}
	if SameServer("not-a-url", "https://ep.example.com") {
		t.Error("bad URL")
	}
}
