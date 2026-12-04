package devices

import "testing"

func TestKind(t *testing.T) {
	s, w := "server", "workstation"
	bad := "toaster"
	for name, tc := range map[string]struct {
		set, reported *string
		os, platform  string
		want          string
	}{
		"a person's kind wins":       {&w, &s, "Microsoft Windows Server 2025", "windows", "workstation"},
		"the agent's role":           {nil, &w, "Microsoft Windows Server 2025", "windows", "workstation"},
		"an unknown role is ignored": {&bad, nil, "Windows 11 Pro", "windows", "workstation"},
		"MeshCentral's description":  {nil, nil, "Microsoft Windows Server 2022 Datacenter", "windows", "server"},
		"a Windows workstation":      {nil, nil, "Windows 11 Pro", "windows", "workstation"},
		"Linux is a server":          {nil, nil, "Ubuntu 24.04", "linux", "server"},
		"macOS is a workstation":     {nil, nil, "macOS 15", "macos", "workstation"},
		"a server named elsewhere":   {nil, nil, "windows server 2019", "other", "server"},
		"unknown":                    {nil, nil, "something", "other", ""},
	} {
		if got := Kind(tc.set, tc.reported, tc.os, tc.platform); got != tc.want {
			t.Errorf("%s: %q, want %q", name, got, tc.want)
		}
	}
}
