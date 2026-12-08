package office

import (
	"regexp"
	"testing"
)

// Every Volume product the support matrix offers has a GVLK, and nothing else does.
func TestGVLKCoversEveryVolumeProduct(t *testing.T) {
	key := regexp.MustCompile(`^[A-Z0-9]{5}(-[A-Z0-9]{5}){4}$`)
	seen := map[string]bool{}
	for _, p := range Products() {
		if p.Licensing != LicensingVolume {
			if _, ok := GVLKs[p.ID]; ok {
				t.Errorf("%s is not a volume product but has a GVLK", p.ID)
			}
			continue
		}
		k, ok := GVLKs[p.ID]
		if !ok {
			t.Errorf("volume product %s has no GVLK", p.ID)
			continue
		}
		if !key.MatchString(k) {
			t.Errorf("%s: %q is not a product key", p.ID, k)
		}
		if seen[k] {
			t.Errorf("%s: key %s is used twice", p.ID, k)
		}
		seen[k] = true
	}
	for id := range GVLKs {
		if _, ok := ProductByID(id); !ok {
			t.Errorf("GVLK for %s, which is not a product", id)
		}
	}
}
