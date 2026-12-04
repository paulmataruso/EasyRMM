//go:build windows

package inventory

import (
	"errors"
	"os"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

var (
	netapi32                    = windows.NewLazySystemDLL("netapi32.dll")
	procNetLocalGroupGetMembers = netapi32.NewProc("NetLocalGroupGetMembers")
	tbs                         = windows.NewLazySystemDLL("tbs.dll")
	procTbsiGetDeviceInfo       = tbs.NewProc("Tbsi_GetDeviceInfo")
)

// security reads the facts the security posture judges (ADR-0082) from the registry, the TPM base services and the
// account API. It needs no PowerShell. It judges nothing; what it cannot read it leaves empty.
func (c Collector) security() *agentproto.SecurityFacts {
	s := &agentproto.SecurityFacts{SecureBoot: secureBoot(), TPM: tpm()}
	users, uerr := localUsers()
	admins, aerr := localAdministrators()
	if uerr != nil || aerr != nil {
		return s
	}
	host, _ := os.Hostname()
	s.AccountsRead = true
	s.Privileged, s.Insecure, s.Inactive = windowsAccounts(users, admins, host, time.Now())
	return s
}

// secureBoot reads the state the firmware left in the registry. The key is there only on a computer that started
// through UEFI, so its absence says there is no UEFI Secure Boot to have.
func secureBoot() string {
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, `SYSTEM\CurrentControlSet\Control\SecureBoot\State`, registry.QUERY_VALUE)
	if err != nil {
		return agentproto.SecureBootUnsupported
	}
	defer k.Close()
	v, _, err := k.GetIntegerValue("UEFISecureBootEnabled")
	switch {
	case err != nil:
		return ""
	case v == 1:
		return agentproto.SecureBootOn
	}
	return agentproto.SecureBootOff
}

// tbsDeviceInfo is TPM_DEVICE_INFO of tbs.h.
type tbsDeviceInfo struct {
	StructVersion    uint32
	TPMVersion       uint32
	TPMInterfaceType uint32
	TPMImpRevision   uint32
}

const (
	tbsTPMNotFound = 0x8028400F // TBS_E_TPM_NOT_FOUND
	tbsSuccess     = 0
)

// tpm asks the TPM base services whether a TPM answers and which version it is.
func tpm() *agentproto.TPMFacts {
	var info tbsDeviceInfo
	r, _, _ := procTbsiGetDeviceInfo.Call(unsafe.Sizeof(info), uintptr(unsafe.Pointer(&info)))
	switch uint32(r) { //nolint:gosec // an HRESULT-style status in the low 32 bits
	case tbsSuccess:
		t := &agentproto.TPMFacts{Present: true}
		switch info.TPMVersion {
		case 1:
			t.Version = "1.2"
		case 2:
			t.Version = "2.0"
		}
		return t
	case tbsTPMNotFound:
		return &agentproto.TPMFacts{}
	}
	return nil
}

// userInfo2 is USER_INFO_2 of lmaccess.h.
type userInfo2 struct {
	Name         *uint16
	Password     *uint16
	PasswordAge  uint32
	Priv         uint32
	HomeDir      *uint16
	Comment      *uint16
	Flags        uint32
	ScriptPath   *uint16
	AuthFlags    uint32
	FullName     *uint16
	UsrComment   *uint16
	Parms        *uint16
	Workstations *uint16
	LastLogon    uint32
	LastLogoff   uint32
	AcctExpires  uint32
	MaxStorage   uint32
	UnitsPerWeek uint32
	LogonHours   *byte
	BadPwCount   uint32
	NumLogons    uint32
	LogonServer  *uint16
	CountryCode  uint32
	CodePage     uint32
}

const (
	filterNormalAccount = 0x0002
	maxPreferredLength  = 0xFFFFFFFF
)

// localUsers lists the local accounts (not the domain's) with their flags and last sign-in.
func localUsers() ([]winUser, error) {
	var out []winUser
	var resume uint32
	for {
		var buf *byte
		var read, total uint32
		err := windows.NetUserEnum(nil, 2, filterNormalAccount, &buf, maxPreferredLength, &read, &total, &resume)
		more := errors.Is(err, windows.ERROR_MORE_DATA)
		if err != nil && !more {
			return nil, err
		}
		if buf != nil {
			for _, u := range unsafe.Slice((*userInfo2)(unsafe.Pointer(buf)), read) {
				w := winUser{Name: windows.UTF16PtrToString(u.Name), Flags: u.Flags}
				if u.LastLogon != 0 {
					w.LastLogon = time.Unix(int64(u.LastLogon), 0)
				}
				out = append(out, w)
			}
			_ = windows.NetApiBufferFree(buf)
		}
		if !more {
			return out, nil
		}
	}
}

// localGroupMembersInfo3 is LOCALGROUP_MEMBERS_INFO_3 of lmaccess.h.
type localGroupMembersInfo3 struct{ DomainAndName *uint16 }

// localAdministrators lists the members of the local Administrators group, by "DOMAIN\name". The group is found by its
// well-known name's translation, so a computer that renamed or localized it is still read.
func localAdministrators() ([]string, error) {
	sid, err := windows.CreateWellKnownSid(windows.WinBuiltinAdministratorsSid)
	if err != nil {
		return nil, err
	}
	name, _, _, err := sid.LookupAccount("")
	if err != nil {
		return nil, err
	}
	group, err := windows.UTF16PtrFromString(name)
	if err != nil {
		return nil, err
	}
	var out []string
	var resume uintptr
	for {
		var buf *byte
		var read, total uint32
		r, _, _ := procNetLocalGroupGetMembers.Call(0, uintptr(unsafe.Pointer(group)), 3, uintptr(unsafe.Pointer(&buf)),
			uintptr(maxPreferredLength), uintptr(unsafe.Pointer(&read)), uintptr(unsafe.Pointer(&total)), uintptr(unsafe.Pointer(&resume)))
		more := windows.Errno(r) == windows.ERROR_MORE_DATA
		if r != 0 && !more {
			return nil, windows.Errno(r)
		}
		if buf != nil {
			for _, m := range unsafe.Slice((*localGroupMembersInfo3)(unsafe.Pointer(buf)), read) {
				out = append(out, windows.UTF16PtrToString(m.DomainAndName))
			}
			_ = windows.NetApiBufferFree(buf)
		}
		if !more {
			return out, nil
		}
	}
}
