package winrm

import (
	"encoding/json"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

func TestActions(t *testing.T) {
	acts := Actions()
	if len(acts) != 3 {
		t.Fatalf("got %d actions, want 3", len(acts))
	}
	for _, a := range acts {
		if _, err := winmod.NewCatalog(a); err != nil {
			t.Errorf("%s: %v", a.Name, err)
		}
	}
}

func TestStatusDecode(t *testing.T) {
	raw := `{"service":{"state":"Running","startType":"Automatic"},"listeners":[{"address":"*","transport":"HTTP","port":5985,"hostname":"","enabled":true,"certThumbprint":""}],"auth":{"Basic":true,"Negotiate":true},"config":{"allowUnencrypted":false},"firewall":[]}`
	acts := Actions()
	for _, a := range acts {
		if a.Name == "winrm.status" {
			if _, err := a.Decode(json.RawMessage(raw)); err != nil {
				t.Fatal(err)
			}
			return
		}
	}
	t.Fatal("winrm.status not found")
}

func TestEnableDecode(t *testing.T) {
	raw := `{"summary":"ok","transport":"HTTP","port":5985,"steps":["Started WinRM"]}`
	acts := Actions()
	for _, a := range acts {
		if a.Name == "winrm.enable" {
			if _, err := a.Decode(json.RawMessage(raw)); err != nil {
				t.Fatal(err)
			}
			return
		}
	}
	t.Fatal("winrm.enable not found")
}

func TestDisableDecode(t *testing.T) {
	raw := `{"summary":"ok","steps":["Stopped WinRM"]}`
	acts := Actions()
	for _, a := range acts {
		if a.Name == "winrm.disable" {
			if _, err := a.Decode(json.RawMessage(raw)); err != nil {
				t.Fatal(err)
			}
			return
		}
	}
	t.Fatal("winrm.disable not found")
}
