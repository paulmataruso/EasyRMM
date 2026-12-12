package agentproto

import (
	"strings"
	"testing"
)

func TestWallpaperPolicyClean(t *testing.T) {
	if (*WallpaperPolicy)(nil).Clean() != nil {
		t.Fatal("nil policy must stay nil")
	}
	if (&WallpaperPolicy{Sessions: 0, Technician: "x"}).Clean() != nil {
		t.Fatal("no session must be nil")
	}
	if g := (&WallpaperPolicy{Sessions: -1, RDPSessions: 2}).Clean(); g == nil || g.Sessions != 0 || g.RDPSessions != 2 {
		t.Fatalf("a brokered RDP session alone is a policy: %+v", g)
	}
	got := (&WallpaperPolicy{Sessions: 5000, Technician: " Ann\x00\nLee ", Organization: strings.Repeat("é", 500), Site: "HQ"}).Clean()
	if got.Sessions != 1000 || got.Technician != "AnnLee" || got.Site != "HQ" {
		t.Fatalf("got %+v", got)
	}
	if n := len([]rune(got.Organization)); n != MaxWallpaperText {
		t.Fatalf("organization has %d characters", n)
	}
}
