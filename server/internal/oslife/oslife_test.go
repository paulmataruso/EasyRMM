package oslife

import (
	"testing"
	"time"
)

func TestLookup(t *testing.T) {
	for _, c := range []struct {
		os    OS
		state string
		label string
	}{
		{OS{ID: "windows", Name: "Windows 11 Pro 24H2", Kernel: "26100.2000"}, StateReported, "Windows 11 24H2 (Home/Pro)"},
		{OS{ID: "windows", Name: "Windows 11 Enterprise 24H2", Kernel: "26100.1"}, StateReported, "Windows 11 24H2 (Enterprise/Education)"},
		{OS{ID: "windows", Name: "Windows 11 Enterprise LTSC 24H2", Kernel: "26100.1"}, StateReported, "Windows 11 24H2 (Enterprise LTSC)"},
		{OS{ID: "windows", Name: "Windows 11 IoT Enterprise LTSC 24H2", Kernel: "26100.1"}, StateReported, "Windows 11 24H2 (IoT Enterprise LTSC)"},
		{OS{ID: "windows", Name: "Windows 10 Pro 22H2", Kernel: "19045.1"}, StateReported, "Windows 10 22H2 (Home/Pro)"},
		{OS{ID: "windows", Name: "Windows Server 2022 Standard 21H2", Kernel: "20348.1"}, StateReported, "Windows Server 2022"},
		{OS{ID: "windows", Name: "Windows 11 Pro", Kernel: "99999"}, StateUnknown, ""},
		{OS{ID: "windows", Name: "Windows"}, StateUnknown, ""},
		{OS{ID: "ubuntu", Version: "24.04"}, StateReported, "Ubuntu 24.04"},
		{OS{ID: "debian", Version: "12"}, StateReported, "Debian 12"},
		{OS{ID: "rocky", Version: "9.4"}, StateReported, "Rocky Linux 9"},
		{OS{ID: "centos", Name: "CentOS Stream 9", Version: "9"}, StateReported, "CentOS Stream 9"},
		{OS{ID: "alpine", Version: "3.23.1"}, StateReported, "Alpine Linux 3.23"},
		{OS{ID: "macos", Version: "13.2"}, StateReported, "macOS 13"},
		{OS{ID: "macos", Version: "15.1"}, StateUnknown, ""},
		{OS{ID: "arch"}, StateUnsupported, ""},
		{OS{ID: "haiku", Version: "1"}, StateUnsupported, ""},
		{OS{}, StateUnknown, ""},
	} {
		got := Lookup(c.os)
		if got.State != c.state || got.Row.Label != c.label {
			t.Errorf("%+v: got %s %q (%s), want %s %q", c.os, got.State, got.Row.Label, got.Reason, c.state, c.label)
		}
	}
}

func TestTable(t *testing.T) {
	seen := map[string]bool{}
	for _, r := range Rows() {
		if _, err := time.Parse(time.DateOnly, r.EOL); err != nil || r.Source == "" || r.Retrieved == "" || r.Label == "" {
			t.Errorf("row %s %s is incomplete", r.Product, r.Cycle)
		}
		if seen[r.Product+" "+r.Cycle] {
			t.Errorf("row %s %s twice", r.Product, r.Cycle)
		}
		seen[r.Product+" "+r.Cycle] = true
	}
	if _, err := time.Parse(time.DateOnly, TableDate()); err != nil {
		t.Errorf("table date %q", TableDate())
	}
}
