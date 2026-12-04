package meshcentral

import (
	"bytes"
	"net/http"
	"testing"
)

// A replacement of the login key (ADR-0057) reaches the client and the
// downloader, and a key of the wrong size is ignored.
func TestSetLoginKeyReplacesTheKeyForTheNextConnection(t *testing.T) {
	first, second := bytes.Repeat([]byte{1}, KeySize), bytes.Repeat([]byte{2}, KeySize)
	c, err := NewClient(ClientOptions{BaseURL: "http://127.0.0.1:1", Key: first})
	if err != nil {
		t.Fatal(err)
	}
	c.SetLoginKey(second)
	c.mu.Lock()
	got := c.key
	c.mu.Unlock()
	if !bytes.Equal(got, second) {
		t.Error("the client kept the old key")
	}
	c.SetLoginKey([]byte("short"))
	c.mu.Lock()
	got = c.key
	c.mu.Unlock()
	if !bytes.Equal(got, second) {
		t.Error("a key of the wrong size replaced it")
	}

	f, err := NewFiles("http://127.0.0.1:1", first)
	if err != nil {
		t.Fatal(err)
	}
	f.mu.Lock()
	f.cookies = []*http.Cookie{{Name: "x", Value: "y"}}
	f.mu.Unlock()
	f.SetLoginKey(second)
	f.SetLoginKey(nil)
	f.mu.Lock()
	defer f.mu.Unlock()
	if !bytes.Equal(f.key, second) || f.cookies != nil {
		t.Error("the downloader kept the old key or its web session")
	}
}
