package agentproto

import (
	"strings"
	"testing"
	"time"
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

func TestWallpaperDesignReference(t *testing.T) {
	id, hash := "0f8fad5b-d9cb-469f-a165-70867728950e", strings.Repeat("a", 64)
	got := (&WallpaperPolicy{Sessions: 1, Design: &WallpaperDesignRef{ID: id, Hash: hash}}).Clean()
	if got.Design == nil || got.Design.ID != id || got.Design.Hash != hash {
		t.Fatalf("a good reference was lost: %+v", got.Design)
	}
	for _, bad := range []WallpaperDesignRef{{ID: "../x", Hash: hash}, {ID: id, Hash: "short"}} {
		if got := (&WallpaperPolicy{Sessions: 1, Design: &bad}).Clean(); got.Design != nil {
			t.Fatalf("%+v was kept", bad)
		}
	}
	if PathWallpaperDesign(id) != "/api/agent/v1/wallpaper/designs/"+id || PathWallpaperAsset(hash) != "/api/agent/v1/wallpaper/assets/"+hash {
		t.Fatal("paths")
	}
	for in, want := range map[time.Duration]string{0: "", 12 * time.Minute: "12 min", 90 * time.Minute: "1 h 30 min", 76 * time.Hour: "3 d 4 h"} {
		if FormatUptime(in) != want {
			t.Fatalf("%v -> %q", in, FormatUptime(in))
		}
	}
}
