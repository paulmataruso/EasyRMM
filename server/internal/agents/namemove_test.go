package agents

import (
	"context"
	"net/url"
	"testing"
)

func TestMeshServerIsWhatMeshCentralWritesInEverySettingsFile(t *testing.T) {
	s := &Service{}
	for in, want := range map[string]string{
		"https://mesh.rmm.example.com":     "wss://mesh.rmm.example.com:443/agent.ashx",
		"https://mesh.rmm.example.com:443": "wss://mesh.rmm.example.com:443/agent.ashx",
		"https://203.0.113.10:4443":        "wss://203.0.113.10:4443/agent.ashx",
		"https://[2001:db8::1]:4443":       "wss://[2001:db8::1]:4443/agent.ashx",
	} {
		u, _ := url.Parse(in)
		s.SetMeshServer(u)
		if got := s.meshServer.Load(); got == nil || *got != want {
			t.Errorf("%s: %v, want %q", in, got, want)
		}
	}
	s.SetMeshServer(nil)
	if got := s.meshServer.Load(); got != nil {
		t.Errorf("remote access off still names %q", *got)
	}
	// Remote access unavailable to a device names nothing, so its agent changes nothing.
	u, _ := url.Parse("https://mesh.rmm.example.com")
	s.SetMeshServer(u)
	if got := s.meshInfo(context.Background(), nil, facts{}, false); got.Server != "" || got.Available {
		t.Errorf("unavailable: %+v", got)
	}
}
