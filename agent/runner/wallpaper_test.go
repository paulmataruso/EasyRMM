package runner

import (
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

type fakeWallpaper struct{ got []*agentproto.WallpaperPolicy }

func (f *fakeWallpaper) Answered(p *agentproto.WallpaperPolicy) { f.got = append(f.got, p) }

func TestWallpaperIsToldEveryAnswerIncludingOnesWithoutThePolicy(t *testing.T) {
	(&Runner{}).wallpaperAnswered(&agentproto.WallpaperPolicy{Sessions: 1}) // none wired: nothing happens
	w := &fakeWallpaper{}
	r := &Runner{Wallpaper: w}
	r.wallpaperAnswered(&agentproto.WallpaperPolicy{Sessions: 1})
	r.wallpaperAnswered(nil)
	if len(w.got) != 2 || w.got[0].Sessions != 1 || w.got[1] != nil {
		t.Fatalf("got %+v", w.got)
	}
}
