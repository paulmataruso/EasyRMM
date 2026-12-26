//go:build windows

package bginfo

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

// SubcommandName is the agent's hidden subcommand that runs in the user's
// session and makes the two calls that only work there.
const SubcommandName = "wallpaper-helper"

// winPlatform is the Platform on a real Windows machine. The agent runs as
// LocalSystem in session 0; it reads and writes the user's registry through
// HKEY_USERS and has a short helper of its own binary run in the user's
// session for the two calls that act on the session.
type winPlatform struct {
	exe string
	dir string
}

// NewPlatform returns the Windows platform. exe is this program, which the
// helper runs from; dir the folder for the pictures.
func NewPlatform(exe, dir string) Platform { return &winPlatform{exe: exe, dir: dir} }

// Sessions lists every session with a signed-in user: the console and each
// RDP session, connected or disconnected (a disconnected session keeps its
// desktop, and so its wallpaper). Session 0 and listeners have no user token.
func (p *winPlatform) Sessions() []Console {
	var info *windows.WTS_SESSION_INFO
	var n uint32
	if err := windows.WTSEnumerateSessions(0, 0, 1, &info, &n); err != nil {
		return nil
	}
	defer windows.WTSFreeMemory(uintptr(unsafe.Pointer(info)))
	var out []Console
	console := windows.WTSGetActiveConsoleSessionId()
	for _, s := range unsafe.Slice(info, n) {
		if s.SessionID == 0 || (s.State != windows.WTSActive && s.State != windows.WTSDisconnected) {
			continue
		}
		var tok windows.Token
		if err := windows.WTSQueryUserToken(s.SessionID, &tok); err != nil {
			continue // nobody signed in there
		}
		u, err := tok.GetTokenUser()
		if err == nil {
			name := ""
			if account, domain, _, aerr := u.User.Sid.LookupAccount(""); aerr == nil {
				name = domain + `\` + account
			}
			out = append(out, Console{Session: s.SessionID, SID: u.User.Sid.String(), User: name,
				IsConsole: s.SessionID == console, Remote: sessionRemote(s.SessionID)})
		}
		_ = tok.Close()
	}
	return out
}

func (p *winPlatform) userKey(sid, sub string, access uint32) (registry.Key, error) {
	path := sid
	if sub != "" {
		path += `\` + sub
	}
	k, err := registry.OpenKey(registry.USERS, path, access)
	if err != nil && errors.Is(err, registry.ErrNotExist) {
		if top, terr := registry.OpenKey(registry.USERS, sid, registry.QUERY_VALUE); terr != nil {
			return 0, ErrNotLoaded
		} else {
			_ = top.Close()
		}
	}
	return k, err
}

// sessionRemote is the real remote end of a session's Remote Desktop connection: the address and port of the TCP connection the
// listener accepted, from WinStationQueryInformationW(WinStationRemoteAddress). It is not WTSClientAddress, which is only what the
// client says about itself. Zero for a session with no remote end (the console) and when the call fails.
func sessionRemote(session uint32) netip.AddrPort {
	buf, err := querySessionRemote(session, remoteAddressSize)
	if err != nil {
		return netip.AddrPort{}
	}
	return parseRemoteAddress(buf)
}

// querySessionRemote makes the call with a buffer of size bytes and returns what it wrote.
func querySessionRemote(session, size uint32) ([]byte, error) {
	buf := make([]byte, size)
	var n uint32
	r, _, err := procWinStationQuery.Call(0, uintptr(session), winStationRemoteAddress, uintptr(unsafe.Pointer(&buf[0])), uintptr(size), uintptr(unsafe.Pointer(&n)))
	if r == 0 {
		return nil, err
	}
	if n == 0 || n > size {
		return nil, fmt.Errorf("the call wrote %d bytes", n)
	}
	return buf[:n], nil
}

const winStationRemoteAddress = 29 // WinStationRemoteAddress

// remoteAddressSize is sizeof(WINSTATIONREMOTEADDRESS). The call refuses every other length with ERROR_INVALID_PARAMETER before
// it asks the session manager, a larger buffer included (seen on Windows 11 24H2: 28, 30, 36 and 64 refused, 32 accepted).
const remoteAddressSize = 32

var procWinStationQuery = windows.NewLazySystemDLL("winsta.dll").NewProc("WinStationQueryInformationW")

const maxValues = 128

func (p *winPlatform) Capture(sid string) ([]Value, error) {
	var out []Value
	for _, tk := range Tracked {
		k, err := p.userKey(sid, tk.Key, registry.QUERY_VALUE)
		if errors.Is(err, registry.ErrNotExist) {
			for _, n := range tk.Names {
				out = append(out, Value{Key: tk.Key, Name: n})
			}
			continue
		}
		if err != nil {
			return nil, err
		}
		names := tk.Names
		if len(names) == 0 {
			// An existing key with no values at all answers io.EOF: that is
			// "nothing to save", not a failure.
			if names, err = k.ReadValueNames(maxValues); err != nil && !errors.Is(err, io.EOF) {
				_ = k.Close()
				return nil, err
			}
		}
		for _, n := range names {
			sz, typ, err := k.GetValue(n, nil)
			if errors.Is(err, registry.ErrNotExist) {
				out = append(out, Value{Key: tk.Key, Name: n})
				continue
			}
			if err != nil || sz > 1<<16 {
				continue
			}
			buf := make([]byte, sz)
			if sz > 0 {
				if _, _, err := k.GetValue(n, buf); err != nil {
					continue
				}
			}
			switch typ {
			case RegSZ, RegExpandSZ, RegBinary, RegDWord, RegQWord:
				out = append(out, Value{Key: tk.Key, Name: n, Present: true, Type: typ, Data: buf})
			}
		}
		_ = k.Close()
	}
	return out, nil
}

func (p *winPlatform) Apply(sid string, values []Value) error {
	var first error
	for _, v := range values {
		var k registry.Key
		var err error
		if v.Present {
			if _, terr := p.userKey(sid, "", registry.QUERY_VALUE); terr != nil {
				return terr
			}
			k, _, err = registry.CreateKey(registry.USERS, sid+`\`+v.Key, registry.SET_VALUE)
		} else {
			k, err = p.userKey(sid, v.Key, registry.SET_VALUE)
			if errors.Is(err, registry.ErrNotExist) {
				continue
			}
		}
		if err != nil {
			if errors.Is(err, ErrNotLoaded) {
				return err
			}
			if first == nil {
				first = err
			}
			continue
		}
		if err := setValue(k, v); err != nil && first == nil {
			first = fmt.Errorf("%s\\%s: %w", v.Key, v.Name, err)
		}
		_ = k.Close()
	}
	return first
}

func setValue(k registry.Key, v Value) error {
	if !v.Present {
		if err := k.DeleteValue(v.Name); err != nil && !errors.Is(err, registry.ErrNotExist) {
			return err
		}
		return nil
	}
	switch v.Type {
	case RegSZ:
		return k.SetStringValue(v.Name, v.String())
	case RegExpandSZ:
		return k.SetExpandStringValue(v.Name, v.String())
	case RegDWord:
		if len(v.Data) == 4 {
			return k.SetDWordValue(v.Name, binary.LittleEndian.Uint32(v.Data))
		}
	case RegQWord:
		if len(v.Data) == 8 {
			return k.SetQWordValue(v.Name, binary.LittleEndian.Uint64(v.Data))
		}
	case RegBinary:
		return k.SetBinaryValue(v.Name, v.Data)
	}
	return nil
}

func (p *winPlatform) Display(c Console) (Display, error) {
	out, err := p.helper(c, "get")
	if err != nil {
		return Display{}, err
	}
	parts := strings.Split(strings.TrimRight(out, "\r\n"), "\t")
	if len(parts) != 3 {
		return Display{}, fmt.Errorf("the helper answered %q", out)
	}
	w, e1 := strconv.Atoi(parts[1])
	h, e2 := strconv.Atoi(parts[2])
	if e1 != nil || e2 != nil {
		return Display{}, fmt.Errorf("the helper answered %q", out)
	}
	return Display{Path: parts[0], Width: w, Height: h}, nil
}

func (p *winPlatform) SetWallpaper(c Console, path string) error {
	_, err := p.helper(c, "set", path)
	return err
}

// Dir creates the picture folder with a protected DACL: SYSTEM and
// Administrators full control, signed-in users read only. The user's own
// process must read the picture; nobody but the agent may write it.
func (p *winPlatform) Dir() (string, error) {
	if err := os.MkdirAll(p.dir, 0o755); err != nil { //nolint:gosec // the DACL below decides who may read it
		return "", err
	}
	sd, err := windows.SecurityDescriptorFromString("D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;AU)")
	if err != nil {
		return "", err
	}
	acl, _, err := sd.DACL()
	if err != nil {
		return "", err
	}
	if err := windows.SetNamedSecurityInfo(p.dir, windows.SE_FILE_OBJECT,
		windows.DACL_SECURITY_INFORMATION|windows.PROTECTED_DACL_SECURITY_INFORMATION, nil, nil, acl, nil); err != nil {
		return "", fmt.Errorf("securing %s: %w", p.dir, err)
	}
	return p.dir, nil
}

func (p *winPlatform) Transcoded(sid string) string {
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, `SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\`+sid, registry.QUERY_VALUE)
	if err != nil {
		return ""
	}
	defer func() { _ = k.Close() }()
	prof, _, err := k.GetStringValue("ProfileImagePath")
	if err != nil || prof == "" {
		return ""
	}
	return filepath.Join(os.ExpandEnv(prof), `AppData\Roaming\Microsoft\Windows\Themes\TranscodedWallpaper`)
}

// helper runs this program's wallpaper-helper in the console user's session
// and returns what it printed. It is given 20 seconds.
func (p *winPlatform) helper(c Console, args ...string) (string, error) {
	var tok windows.Token
	if err := windows.WTSQueryUserToken(c.Session, &tok); err != nil {
		return "", fmt.Errorf("opening the user's token: %w", err)
	}
	defer func() { _ = tok.Close() }()
	var env *uint16
	if err := windows.CreateEnvironmentBlock(&env, tok, false); err != nil {
		return "", fmt.Errorf("the user's environment: %w", err)
	}
	defer func() { _ = windows.DestroyEnvironmentBlock(env) }()

	sa := windows.SecurityAttributes{Length: uint32(unsafe.Sizeof(windows.SecurityAttributes{})), InheritHandle: 1}
	var rd, wr windows.Handle
	if err := windows.CreatePipe(&rd, &wr, &sa, 0); err != nil {
		return "", err
	}
	defer func() { _ = windows.CloseHandle(rd) }()
	if err := windows.SetHandleInformation(rd, windows.HANDLE_FLAG_INHERIT, 0); err != nil {
		_ = windows.CloseHandle(wr)
		return "", err
	}
	nul, err := windows.CreateFile(windows.StringToUTF16Ptr("NUL"), windows.GENERIC_READ|windows.GENERIC_WRITE, windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE, &sa, windows.OPEN_EXISTING, 0, 0)
	if err != nil {
		_ = windows.CloseHandle(wr)
		return "", err
	}
	defer func() { _ = windows.CloseHandle(nul) }()

	cmd := windows.ComposeCommandLine(append([]string{p.exe, SubcommandName}, args...))
	cmdPtr, err := windows.UTF16PtrFromString(cmd)
	if err != nil {
		_ = windows.CloseHandle(wr)
		return "", err
	}
	exePtr, err := windows.UTF16PtrFromString(p.exe)
	if err != nil {
		_ = windows.CloseHandle(wr)
		return "", err
	}
	si := windows.StartupInfo{
		Cb:         uint32(unsafe.Sizeof(windows.StartupInfo{})),
		Desktop:    windows.StringToUTF16Ptr(`winsta0\default`),
		Flags:      windows.STARTF_USESTDHANDLES | windows.STARTF_USESHOWWINDOW,
		ShowWindow: windows.SW_HIDE,
		StdInput:   nul,
		StdOutput:  wr,
		StdErr:     nul,
	}
	var pi windows.ProcessInformation
	err = windows.CreateProcessAsUser(tok, exePtr, cmdPtr, nil, nil, true,
		windows.CREATE_UNICODE_ENVIRONMENT|windows.CREATE_NO_WINDOW, env, nil, &si, &pi)
	_ = windows.CloseHandle(wr) // the child holds its own copy
	if err != nil {
		return "", fmt.Errorf("starting the helper in the user's session: %w", err)
	}
	defer func() { _ = windows.CloseHandle(pi.Thread); _ = windows.CloseHandle(pi.Process) }()
	ev, _ := windows.WaitForSingleObject(pi.Process, 20000)
	if ev != windows.WAIT_OBJECT_0 {
		_ = windows.TerminateProcess(pi.Process, 1)
		return "", errors.New("the helper did not finish in 20 seconds")
	}
	var code uint32
	_ = windows.GetExitCodeProcess(pi.Process, &code)
	f := os.NewFile(uintptr(rd), "pipe")
	rd = 0
	b, _ := io.ReadAll(io.LimitReader(f, 64<<10))
	if code != 0 {
		return "", fmt.Errorf("the helper failed (exit %d): %s", code, strings.TrimSpace(string(b)))
	}
	return string(b), nil
}

var (
	user32           = windows.NewLazySystemDLL("user32.dll")
	procSPI          = user32.NewProc("SystemParametersInfoW")
	procGetMetrics   = user32.NewProc("GetSystemMetrics")
	procSetDPIAware  = user32.NewProc("SetProcessDPIAware")
	kernel32         = windows.NewLazySystemDLL("kernel32.dll")
	procGetTickCount = kernel32.NewProc("GetTickCount64")
)

const (
	spiGetDeskWallpaper = 0x0073
	spiSetDeskWallpaper = 0x0014
	// spifSendChange tells the shell the wallpaper changed. SPIF_UPDATEINIFILE
	// (0x1) is never passed: the user's profile is not written by the call,
	// and whether Windows writes it anyway is handled by the restore.
	spifSendChange = 0x2
)

// RunHelper is the wallpaper-helper subcommand: it runs in the user's
// session. "get" prints the wallpaper path, the screen's width and height,
// tab separated; "set <path>" sets the wallpaper for this session.
func RunHelper(args []string, out io.Writer) error {
	if len(args) == 0 {
		return errors.New("usage: wallpaper-helper get | set <path>")
	}
	_, _, _ = procSetDPIAware.Call()
	switch args[0] {
	case "get":
		buf := make([]uint16, 520)
		r, _, e := procSPI.Call(spiGetDeskWallpaper, uintptr(len(buf)), uintptr(unsafe.Pointer(&buf[0])), 0)
		if r == 0 {
			return fmt.Errorf("SPI_GETDESKWALLPAPER: %w", e)
		}
		w, _, _ := procGetMetrics.Call(0)
		h, _, _ := procGetMetrics.Call(1)
		_, err := fmt.Fprintf(out, "%s\t%d\t%d\n", windows.UTF16ToString(buf), w, h)
		return err
	case "set":
		if len(args) != 2 {
			return errors.New("usage: wallpaper-helper set <path>")
		}
		ptr, err := syscall.UTF16PtrFromString(args[1])
		if err != nil {
			return err
		}
		r, _, e := procSPI.Call(spiSetDeskWallpaper, 0, uintptr(unsafe.Pointer(ptr)), spifSendChange)
		if r == 0 {
			return fmt.Errorf("SPI_SETDESKWALLPAPER: %w", e)
		}
		return nil
	}
	return errors.New("unknown wallpaper-helper command " + args[0])
}

// machineDomain is the Active Directory domain the computer has joined, ""
// for a workgroup.
func machineDomain() string {
	var name *uint16
	var status uint32
	if err := windows.NetGetJoinInformation(nil, &name, &status); err != nil {
		return ""
	}
	defer func() { _ = windows.NetApiBufferFree((*byte)(unsafe.Pointer(name))) }()
	if status != windows.NetSetupDomainName {
		return ""
	}
	return windows.UTF16PtrToString(name)
}

// uptime is the time since the machine started.
func uptime() time.Duration {
	r, _, _ := procGetTickCount.Call()
	return time.Duration(r) * time.Millisecond //nolint:gosec // milliseconds since boot
}

var _ = context.Background
