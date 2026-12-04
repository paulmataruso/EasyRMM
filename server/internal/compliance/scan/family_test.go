package scan

import "testing"

func TestFamily(t *testing.T) {
	for d, want := range map[string]string{
		"Ubuntu 24.04.1 LTS":                    FamilyDebian,
		"Debian GNU/Linux 12 (bookworm)":        FamilyDebian,
		"Rocky Linux 9.4 (Blue Onyx)":           FamilyRHEL,
		"Red Hat Enterprise Linux 8.10 (Ootpa)": FamilyRHEL,
		"AlmaLinux 9.3":                         FamilyRHEL,
		"Arch Linux":                            "",
		"":                                      "",
	} {
		if got := Family(d); got != want {
			t.Errorf("%q: %q, want %q", d, got, want)
		}
	}
}

func TestFamilyOf(t *testing.T) {
	if FamilyOf([]byte(`{"os":"linux","family":"rhel"}`)) != "rhel" || FamilyOf([]byte(`{"os":"linux"}`)) != "" || FamilyOf(nil) != "" {
		t.Error("family of a platform")
	}
}

func TestFamilyFits(t *testing.T) {
	for _, c := range []struct {
		profile, platform, desc string
		want                    bool
	}{
		{"", "linux", "Ubuntu 24.04", true},
		{"debian", "linux", "Ubuntu 24.04", true},
		{"debian", "linux", "Rocky Linux 9", false},
		{"rhel", "linux", "Debian GNU/Linux 12", false},
		{"rhel", "linux", "Fedora Linux 40", true},
		{"rhel", "linux", "Mystery OS", true},
		{"rhel", "windows", "Windows Server 2025", true},
	} {
		if got := FamilyFits(c.profile, c.platform, c.desc); got != c.want {
			t.Errorf("%+v: %v", c, got)
		}
	}
}
