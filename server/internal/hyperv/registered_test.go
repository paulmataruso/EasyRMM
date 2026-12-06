package hyperv

import (
	"fmt"
	"testing"
)

func TestCompactRegistered(t *testing.T) {
	got := compactRegistered([]string{
		"22222222-2222-4222-8222-222222222222",
		"{11111111-1111-4111-8111-111111111111}",
		"11111111-AAAA-4111-8111-111111111111", // same first eight characters: one entry
		"short",
	})
	if got != "1111111122222222" {
		t.Errorf("compact list: %q", got)
	}
	if compactRegistered(nil) != "" {
		t.Error("an empty list is the empty text")
	}
}

// 1,500 VMs fit in a job's parameters; the old full-ID form held about 400.
func TestCompactRegisteredCapacity(t *testing.T) {
	ids := make([]string, 0, 1500)
	for i := 0; i < 1500; i++ {
		ids = append(ids, fmt.Sprintf("%08x-0000-4000-8000-000000000000", i*2654435))
	}
	if n := len(compactRegistered(ids)); n > 12000 {
		t.Errorf("1,500 VMs take %d bytes", n)
	}
}
