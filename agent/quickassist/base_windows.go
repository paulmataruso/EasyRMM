package quickassist

import (
	"fmt"
	"os"

	"golang.org/x/sys/windows"
)

// baseSDDL is the base folder's DACL: SYSTEM and Administrators full control, and, when the runner is not elevated, the account that
// runs it. It is protected (it takes nothing from the folder above, where BUILTIN\Users can read under ProgramData) and its entries
// apply to everything made below (OICI).
func baseSDDL(elevated bool, userSID string) string {
	sddl := "D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)"
	if !elevated && userSID != "" {
		sddl += "(A;OICI;FA;;;" + userSID + ")"
	}
	return sddl
}

// PrepareBase makes the base folder and gives it a protected DACL, so that other local users cannot read the session folders under
// it (the EasyPatch agent's data and key, the support log) while a session runs.
func PrepareBase(base string) error {
	tok := windows.GetCurrentProcessToken()
	sid := ""
	if u, err := tok.GetTokenUser(); err == nil {
		sid = u.User.Sid.String()
	}
	return prepareBase(base, tok.IsElevated(), sid)
}

// prepareBase is PrepareBase for a runner that is, or is not, elevated and runs as the account with the SID userSID.
func prepareBase(base string, elevated bool, userSID string) error {
	if err := os.MkdirAll(base, 0o700); err != nil {
		return err
	}
	sd, err := windows.SecurityDescriptorFromString(baseSDDL(elevated, userSID))
	if err != nil {
		return err
	}
	acl, _, err := sd.DACL()
	if err != nil {
		return err
	}
	if err := windows.SetNamedSecurityInfo(base, windows.SE_FILE_OBJECT,
		windows.DACL_SECURITY_INFORMATION|windows.PROTECTED_DACL_SECURITY_INFORMATION, nil, nil, acl, nil); err != nil {
		return fmt.Errorf("securing %s: %w", base, err)
	}
	return nil
}
