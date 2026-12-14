package quickassist

import (
	"cmp"
	"context"
	"crypto/rand"
	"encoding/hex"
	"io"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"testing"
	"unsafe"

	"golang.org/x/sys/windows"

	"github.com/paulmataruso/easyrmm/agent/meshagent"
)

var (
	advapi32                 = windows.NewLazySystemDLL("advapi32.dll")
	pLogonUser               = advapi32.NewProc("LogonUserW")
	pImpersonateLoggedOnUser = advapi32.NewProc("ImpersonateLoggedOnUser")
)

// localUser is a temporary local standard user, made for a test.
type localUser struct {
	name, pass string
	token      windows.Token
	sid        string
}

// newLocalUser makes a standard local user and logs it on, or skips the test when the machine does not let it (not an administrator,
// a domain controller, a policy that refuses local logon).
func newLocalUser(t *testing.T) *localUser {
	t.Helper()
	if !windows.GetCurrentProcessToken().IsElevated() {
		t.Skip("creating a local user needs an elevated test run")
	}
	var b [4]byte
	_, _ = rand.Read(b[:])
	u := &localUser{name: "eqatest" + hex.EncodeToString(b[:]), pass: "Eq!" + hex.EncodeToString(b[:]) + "Zz9"}
	if out, err := exec.Command("net", "user", u.name, u.pass, "/add").CombinedOutput(); err != nil { //nolint:gosec // a name this test made
		t.Skipf("cannot create a local user: %v: %s", err, out)
	}
	t.Cleanup(func() { _ = exec.Command("net", "user", u.name, "/delete").Run() }) //nolint:gosec // a name this test made
	name, _ := windows.UTF16PtrFromString(u.name)
	dom, _ := windows.UTF16PtrFromString(".")
	pass, _ := windows.UTF16PtrFromString(u.pass)
	const logon32LogonInteractive, logon32ProviderDefault = 2, 0
	r, _, err := pLogonUser.Call(uintptr(unsafe.Pointer(name)), uintptr(unsafe.Pointer(dom)), uintptr(unsafe.Pointer(pass)),
		logon32LogonInteractive, logon32ProviderDefault, uintptr(unsafe.Pointer(&u.token)))
	if r == 0 {
		t.Skipf("cannot log the test user on: %v", err)
	}
	t.Cleanup(func() { _ = u.token.Close() })
	tu, err := u.token.GetTokenUser()
	if err != nil {
		t.Fatal(err)
	}
	u.sid = tu.User.Sid.String()
	return u
}

// as runs f on this goroutine's thread with the user's token, so that every file call in it is the user's, as when the runner is
// started by that user. A fault of the impersonation itself fails the test.
func (u *localUser) as(t *testing.T, f func()) {
	t.Helper()
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if r, _, err := pImpersonateLoggedOnUser.Call(uintptr(u.token)); r == 0 {
		t.Skipf("cannot impersonate the test user: %v", err)
	}
	defer func() {
		if err := windows.RevertToSelf(); err != nil {
			t.Fatalf("RevertToSelf: %v", err)
		}
	}()
	f()
}

// A standard user who runs the Quick Assist program unelevated can stage MeshAgent in the session folder (it creates .meshagent-<n>
// there, then the program and the settings), while another standard user cannot read what is staged. This is the case that failed on a
// real Windows 11 with "open ...\mesh\.meshagent-1727530823: Access is denied".
func TestUnelevatedStandardUserStagesMeshAndOthersCannotRead(t *testing.T) {
	user, other := newLocalUser(t), newLocalUser(t)
	// A folder every user may make folders in, outside the test user's profile (the runner's base is under that profile).
	root := filepath.Join(cmp.Or(os.Getenv("PUBLIC"), `C:\Users\Public`), "eqa-test-"+user.name)
	if err := os.MkdirAll(root, 0o777); err != nil { //nolint:gosec // a test folder
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(root) })
	base := filepath.Join(root, "QuickAssist")
	session := filepath.Join(base, "easyrmm-qa-test")
	mesh := filepath.Join(session, "mesh")

	user.as(t, func() {
		// What the runner does as an unelevated user: the base folder, the session folder, then MeshAgent's folder and files.
		if err := prepareBase(base, false, user.sid); err != nil {
			t.Fatalf("base: %v", err)
		}
		if err := os.Mkdir(session, 0o700); err != nil {
			t.Fatalf("session folder: %v", err)
		}
		m := meshagent.NewManager(mesh, meshagent.ModeAdHoc, nil, slog.New(slog.NewTextHandler(io.Discard, nil)))
		err := m.Stage(context.Background(), func(w io.Writer) error { _, err := io.WriteString(w, "MZ fake meshagent"); return err }, []byte("MeshID=0x1\n"))
		if err != nil {
			t.Fatalf("Stage as an unelevated standard user: %v", err)
		}
		for _, f := range []string{"meshagent.exe", "meshagent.msh"} {
			if _, err := os.Stat(filepath.Join(mesh, f)); err != nil {
				t.Errorf("%s not staged: %v", f, err)
			}
		}
		// MeshAgent makes its database beside it.
		if err := os.WriteFile(filepath.Join(mesh, "meshagent.db"), []byte("x"), 0o600); err != nil {
			t.Errorf("a file made in the mesh folder: %v", err)
		}
	})
	other.as(t, func() {
		for _, dir := range []string{base, session, mesh} {
			if _, err := os.ReadDir(dir); err == nil {
				t.Errorf("another standard user can read %s", dir)
			}
		}
		if _, err := os.ReadFile(filepath.Join(mesh, "meshagent.msh")); err == nil {
			t.Error("another standard user can read the staged settings")
		}
	})
}
