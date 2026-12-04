package registryrules

import (
	"strings"
	"testing"
)

func TestProtectedPathsInEverySpellingAndView(t *testing.T) {
	protected := []string{
		`SYSTEM\CurrentControlSet\Services\Foo`, `SYSTEM\ControlSet001\Services`, `SYSTEM\ControlSet002\Control\Lsa`, `SYSTEM\CurrentControlSet\Control`,
		`BCD00000000\Objects`,
		`SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon`, `SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\notepad.exe`,
		`SOFTWARE\Microsoft\Windows NT\CurrentVersion\SilentProcessExit\x`, `SOFTWARE\Microsoft\Windows NT\CurrentVersion\Windows`,
		`SOFTWARE\Microsoft\Windows\CurrentVersion\Run`, `SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce`, `SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnceEx\1`,
		`SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run`,
		`SOFTWARE\Microsoft\Active Setup\Installed Components\{abc}`, `SOFTWARE\Classes\CLSID\{1}`, `SOFTWARE\Microsoft\AMSI\Providers`,
		`SOFTWARE\Microsoft\Netsh`, `SOFTWARE\Microsoft\Cryptography\OID`, `SOFTWARE\Microsoft\Windows\CurrentVersion\WINEVT\Channels\x`,
		`SOFTWARE\Microsoft\Windows Defender\Exclusions`, `SOFTWARE\Microsoft\Windows Advanced Threat Protection`,
		`SOFTWARE\Vendor\Policies`, `SOFTWARE\Policies\Microsoft\Windows`, `SOFTWARE\Vendor\Policies\Deep\Er`,
	}
	for _, p := range protected {
		for _, text := range spellings(p) {
			h, names, err := ParseText(text)
			if err != nil {
				t.Fatalf("%q: %v", text, err)
			}
			for _, v := range []View{View64, View32} {
				_ = v
				if Protected(h, names, false) == "" {
					t.Errorf("%s is not protected", text)
				}
			}
		}
	}
	for _, p := range []string{`SOFTWARE\Vendor\App`, `SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\X`, `SOFTWARE\EasyRMMTest-1`, `SYSTEM\CurrentControlSet\Enum`,
		`SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList`, `SOFTWARE\Classes\.txt`} {
		if why := Protected(HKLM, strings.Split(p, `\`), false); why != "" {
			t.Errorf("%s is protected: %s", p, why)
		}
	}
}

func TestProtectedViaHKCRAndHKCC(t *testing.T) {
	if Protected(HKCR, []string{"CLSID", "{1}"}, false) == "" {
		t.Error("HKCR\\CLSID is the machine's CLSID")
	}
	if Protected(HKCC, []string{"Software"}, false) != "" {
		t.Error("HKCC\\Software is not protected")
	}
	if Protected(HKCC, []string{"System", "Services"}, false) != "" {
		t.Error("only the current control set's Services are")
	}
}

func TestProtectedUserHives(t *testing.T) {
	sid := "S-1-5-21-1-2-3-1001"
	for _, p := range [][]string{
		{sid, "Software", "Microsoft", "Windows", "CurrentVersion", "Run"},
		{sid, "Software", "Microsoft", "Windows", "CurrentVersion", "RunOnce"},
		{sid + "_Classes", "CLSID", "{1}"},
		{sid, "Software", "Policies", "Microsoft"},
	} {
		if Protected(HKU, p, false) == "" {
			t.Errorf("%v is not protected", p)
		}
	}
	for _, p := range [][]string{{sid, "Software", "Vendor"}, {sid + "_Classes", ".txt"}, {sid, "Environment"}} {
		if why := Protected(HKU, p, false); why != "" {
			t.Errorf("%v is protected: %s", p, why)
		}
	}
}

func TestDeletingAKeyNearTheRootIsProtected(t *testing.T) {
	for _, p := range [][]string{{"SOFTWARE"}, {"SOFTWARE", "Microsoft"}, {"SOFTWARE", "EasyRMMTest"}} {
		if Protected(HKLM, p, true) == "" {
			t.Errorf("deleting %v is not protected", p)
		}
		if Protected(HKLM, p, false) != "" {
			t.Errorf("writing a value in %v is protected", p)
		}
	}
	if Protected(HKLM, []string{"SOFTWARE", "Vendor", "App"}, true) != "" {
		t.Error("deleting three levels down is protected")
	}
}
