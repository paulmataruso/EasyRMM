//go:build integration

package quickassist_test

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/quickassist"
)

// TestBrandingThemeAccentBanner covers the v2 appearance (ADR-0145): the theme,
// accent and overlay-bar template flow through to the runner configuration, and
// bad values are refused.
func TestBrandingThemeAccentBanner(t *testing.T) {
	f := newFx(t)
	admin := f.superAdmin()

	theme, accent, banner := quickassist.ThemeLight, "#123abc", "%technician% has control of %computer%"
	if _, err := f.svc.SetBranding(f.ctx, admin, quickassist.BrandingPatch{Theme: &theme, Accent: &accent, Banner: &banner}, nil, false); err != nil {
		t.Fatal(err)
	}
	if cfg, err := f.svc.RunnerConfig(f.ctx); err != nil || cfg.Theme != quickassist.ThemeLight || cfg.Accent != "#123abc" || cfg.Banner != banner {
		t.Fatalf("runner config: %+v %v", cfg, err)
	}

	// A theme that is neither dark nor light, and an accent that is not a hex
	// color, are refused, as is a banner past its limit.
	badTheme := "purple"
	if _, err := f.svc.SetBranding(f.ctx, admin, quickassist.BrandingPatch{Theme: &badTheme}, nil, false); !invalid(err) {
		t.Fatalf("a bad theme was accepted: %v", err)
	}
	badAccent := "red"
	if _, err := f.svc.SetBranding(f.ctx, admin, quickassist.BrandingPatch{Accent: &badAccent}, nil, false); !invalid(err) {
		t.Fatalf("a bad accent was accepted: %v", err)
	}
	long := strings.Repeat("x", quickassist.MaxBanner+1)
	if _, err := f.svc.SetBranding(f.ctx, admin, quickassist.BrandingPatch{Banner: &long}, nil, false); !invalid(err) {
		t.Fatalf("an over-long banner was accepted: %v", err)
	}
}
