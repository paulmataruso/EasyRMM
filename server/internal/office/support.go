package office

import (
	"fmt"
	"strings"
)

// OS describes a Windows computer for the support matrix. Build is the Windows
// build number from inventory (for example 20348); the server and LTSC flags
// tell apart the builds that client and server share (17763 is both Windows
// 10 LTSC 2019 and Windows Server 2019; 26100 is Windows 11 24H2, Windows 11
// LTSC 2024 and Windows Server 2025).
type OS struct {
	Server bool
	// LTSC is true for the long-term servicing editions of Windows (Enterprise
	// LTSC, IoT Enterprise LTSC).
	LTSC  bool
	Build int
	// Arch is "x64", "arm64" or "x86"; empty means x64.
	Arch string
}

// ParseOS builds an OS from the strings inventory holds: the OS caption (for
// example "Microsoft Windows Server 2022 Standard" or "Windows 10 Enterprise
// LTSC 2021"), the build number and the architecture.
func ParseOS(caption string, build int, arch string) OS {
	c := strings.ToLower(caption)
	o := OS{Server: strings.Contains(c, "server"), LTSC: strings.Contains(c, "ltsc") || strings.Contains(c, "ltsb"), Build: build}
	switch strings.ToLower(strings.TrimSpace(arch)) {
	case "arm64", "aarch64", "arm 64-bit":
		o.Arch = "arm64"
	case "x86", "i386", "i686", "32-bit":
		o.Arch = "x86"
	default:
		o.Arch = "x64"
	}
	return o
}

// Verdict is the answer of the support matrix for one family on one computer.
type Verdict struct {
	Allowed bool `json:"allowed"`
	// Reason is one sentence saying why the install is refused (Allowed is
	// false). The console shows it per device before anything is sent.
	Reason string `json:"reason,omitempty"`
	// Note is a warning on an allowed install: Microsoft no longer lists the
	// combination, but still supports or patches it for a time.
	Note string `json:"note,omitempty"`
}

func refuse(format string, a ...any) Verdict { return Verdict{Reason: fmt.Sprintf(format, a...)} }
func allow() Verdict                         { return Verdict{Allowed: true} }
func allowWith(note string) Verdict          { return Verdict{Allowed: true, Note: note} }

// osKind names what a build is, for the matrix and for messages.
type osKind int

const (
	osUnknown osKind = iota
	osWin11
	osWin11LTSC2024
	osWin10
	osWin10LTSC2021
	osWin10LTSC2019
	osWin10Old // an older Windows 10 build, or Windows 10 LTSB/LTSC 2016
	osServer2016
	osServer2019
	osServer2022
	osServer2025
)

func (o OS) kind() osKind {
	if o.Server {
		switch o.Build {
		case 14393:
			return osServer2016
		case 17763:
			return osServer2019
		case 20348:
			return osServer2022
		case 26100:
			return osServer2025
		}
		return osUnknown
	}
	switch {
	case o.Build >= 22000:
		if o.LTSC && o.Build == 26100 {
			return osWin11LTSC2024
		}
		return osWin11
	case o.LTSC && o.Build == 19044:
		return osWin10LTSC2021
	case o.LTSC && o.Build == 17763:
		return osWin10LTSC2019
	case o.LTSC && o.Build > 0:
		return osWin10Old
	case o.Build == 19044 || o.Build == 19045:
		return osWin10
	case o.Build >= 10240:
		return osWin10Old
	}
	return osUnknown
}

// Describe names the operating system in words for messages.
func (o OS) Describe() string {
	switch o.kind() {
	case osWin11:
		return "Windows 11"
	case osWin11LTSC2024:
		return "Windows 11 Enterprise LTSC 2024"
	case osWin10:
		return "Windows 10"
	case osWin10LTSC2021:
		return "Windows 10 LTSC 2021"
	case osWin10LTSC2019:
		return "Windows 10 LTSC 2019"
	case osWin10Old:
		return fmt.Sprintf("this Windows 10 build (%d)", o.Build)
	case osServer2016:
		return "Windows Server 2016"
	case osServer2019:
		return "Windows Server 2019"
	case osServer2022:
		return "Windows Server 2022"
	case osServer2025:
		return "Windows Server 2025"
	}
	return fmt.Sprintf("Windows build %d", o.Build)
}

// Support is the operating-system support matrix: rows are (family x OS kind),
// the answer is allowed, allowed with a note, or a refusal sentence. Unknown
// builds are refused. The device script re-checks the same rows.
//
// Sources, all read on 2026-12-07:
//   - Office LTSC 2024 and LTSC 2021 (Windows):
//     https://support.microsoft.com/en-us/office/system-requirements/office-suites-for-enterprise-business-education-and-government
//     LTSC 2024 "Windows 11, Windows 11 LTSC 2024, Windows 10 LTSC 2021,
//     Windows 10 LTSC 2019, Windows Server 2025, or Windows Server 2022";
//     "For ARM-based devices, Windows 11 is the minimum supported operating
//     system". LTSC 2021 the same list plus Windows Server 2019. Plain
//     Windows 10 is in neither row. For LTSC 2021 the plan (and the older
//     requirements table) listed Windows 10; Windows 10 support ended on
//     2025-10-14, so plain Windows 10 is allowed for LTSC 2021 with a note
//     and refused for LTSC 2024, which never listed it.
//   - Microsoft 365 Apps, client OS:
//     https://support.microsoft.com/en-us/office/system-requirements/system-requirements-for-microsoft-365-for-business-education-and-government-use
//     "Windows 11, Windows Server 2025, or Windows Server 2022".
//   - Microsoft 365 Apps on Windows 10:
//     https://learn.microsoft.com/en-us/microsoft-365-apps/end-of-support/windows-10-support
//     (updated 2026-12-02): Windows 10 support ended on 2025-10-14; security
//     updates for Microsoft 365 Apps continue until 2028-10-10; feature
//     updates until version 2608. Allowed with a note. Windows 10 builds
//     other than 22H2 (19045) and LTSC 2021 (19044), and Windows 10 LTSC
//     2019 and 2016, are not covered by that page: refused (not verified).
//   - Microsoft 365 Apps on Windows Server:
//     https://learn.microsoft.com/en-us/microsoft-365-apps/end-of-support/windows-server-support
//     (updated 2026-12-02): Server 2025 supported while in Mainstream
//     Support (to 2029-10); Server 2022 supported while in Mainstream
//     Support (ended 2026-10), security updates to 2028-10-10, feature
//     updates until version 2608 (allowed with a note); Server 2019 and 2016:
//     support ended on 2025-10-14, so refused.
//   - Windows build numbers: Windows Server 2016 14393, 2019 17763, 2022
//     20348, 2025 26100; Windows 10 LTSC 2019 17763, LTSC 2021 19044, 22H2
//     19045; Windows 11 22000 and later; Windows 11 LTSC 2024 26100.
func Support(f Family, o OS) Verdict {
	k := o.kind()
	if k == osUnknown {
		return refuse("EasyRMM does not recognize this Windows version (build %d), so Office is not installed on it.", o.Build)
	}
	name := o.Describe()
	switch f {
	case FamilyM365:
		return m365Support(k, name)
	case FamilyLTSC2024:
		switch k {
		case osWin11, osWin11LTSC2024, osWin10LTSC2021, osWin10LTSC2019, osServer2022, osServer2025:
			return allow()
		case osWin10:
			return refuse("Office LTSC 2024 does not support Windows 10 except the LTSC editions; use Windows 11, or choose Office LTSC 2021 or Microsoft 365 Apps.")
		}
		return refuse("Office LTSC 2024 is not supported on %s; it runs on Windows 11, Windows 10 LTSC 2021 and 2019, and Windows Server 2022 and 2025.", name)
	case FamilyLTSC2021:
		switch k {
		case osWin11, osWin11LTSC2024, osWin10LTSC2021, osWin10LTSC2019, osServer2019, osServer2022, osServer2025:
			return allow()
		case osWin10:
			return allowWith("Windows 10 support ended on 14 October 2025 and Microsoft's current requirements table no longer lists it for Office LTSC 2021.")
		}
		return refuse("Office LTSC 2021 is not supported on %s; it runs on Windows 11, Windows 10 LTSC, and Windows Server 2019, 2022 and 2025.", name)
	}
	return refuse("Unknown Office family.")
}

func m365Support(k osKind, name string) Verdict {
	switch k {
	case osWin11, osWin11LTSC2024, osServer2025:
		return allow()
	case osWin10, osWin10LTSC2021:
		return allowWith("Windows 10 support ended on 14 October 2025; Microsoft 365 Apps gets security updates on it until 10 October 2028 and no new features after version 2608. Move this computer to Windows 11.")
	case osServer2022:
		return allowWith("Windows Server 2022 left Mainstream Support in October 2026; Microsoft 365 Apps gets security updates on it until 10 October 2028 and no new features after version 2608.")
	case osServer2019, osServer2016:
		return refuse("Microsoft ended support for Microsoft 365 Apps on %s on 14 October 2025; use Windows Server 2022 or 2025, Windows 11, or choose Office LTSC 2021 on Server 2019.", name)
	}
	return refuse("Microsoft 365 Apps is not supported on %s; it runs on Windows 11 and Windows Server 2022 and 2025.", name)
}

// CheckArch applies the architecture rules to a chosen edition ("32" or
// "64"): 32-bit Windows gets only 32-bit Office; Arm-based computers need
// Windows 11 and only 64-bit Office ("Arm-based devices require Windows 11 or
// later ... The 32-bit version of Microsoft 365 Apps isn't supported on these
// devices", ODT configuration options, same page as Channels). It returns ""
// when the edition is fine.
func CheckArch(o OS, edition string) string {
	switch o.Arch {
	case "x86":
		if edition != "32" {
			return "This computer runs 32-bit Windows, so only 32-bit Office can be installed."
		}
	case "arm64":
		if edition != "64" {
			return "Arm-based computers run only 64-bit Office."
		}
		if o.Server || o.Build < 22000 {
			return "Arm-based computers need Windows 11 to run Office."
		}
	}
	return ""
}

// Check is Support plus CheckArch for one family: the verdict for installing
// the family at edition on o.
func Check(f Family, o OS, edition string) Verdict {
	v := Support(f, o)
	if !v.Allowed {
		return v
	}
	if msg := CheckArch(o, edition); msg != "" {
		return refuse("%s", msg)
	}
	return v
}
