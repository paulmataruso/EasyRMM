//go:build windows

package hvrelay

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// powershell runs a short script in Windows PowerShell and returns what it printed. For test set-up and checks only.
func powershell(t *testing.T, script string) string {
	t.Helper()
	cmd := exec.Command("powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", script) //nolint:gosec // a test, fixed scripts
	var out, errOut bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &errOut
	if err := cmd.Run(); err != nil {
		t.Fatalf("powershell: %v\n%s\n%s", err, out.String(), errOut.String())
	}
	return strings.TrimSpace(out.String())
}

var logonUserW = windows.NewLazySystemDLL("advapi32.dll").NewProc("LogonUserW")

// logsOn tries a network sign-in of a local account with a password, as VMMS's console sign-in does.
func logsOn(user string, pw []byte) error {
	u, err := windows.UTF16PtrFromString(user)
	if err != nil {
		return err
	}
	d, _ := windows.UTF16PtrFromString(".")
	p, err := windows.UTF16PtrFromString(string(pw))
	if err != nil {
		return err
	}
	var h windows.Handle
	const logon32LogonNetwork, logon32ProviderDefault = 3, 0
	r, _, e := logonUserW.Call(uintptr(unsafe.Pointer(u)), uintptr(unsafe.Pointer(d)), uintptr(unsafe.Pointer(p)), logon32LogonNetwork, logon32ProviderDefault, uintptr(unsafe.Pointer(&h)))
	if r == 0 {
		return e
	}
	_ = windows.CloseHandle(h)
	return nil
}

// TestAccountsOnWindows makes, uses and removes real temporary console accounts on a Windows computer with Hyper-V: a real VM, the
// real Grant-VMConnectAccess, a real network logon with the made password, then the removal, and the dead-man's sweep. It runs only
// where EASYRMM_TEST_HV_ACCOUNTS=1 (the CI Windows runner, as its administrator), since it creates accounts and a VM.
func TestAccountsOnWindows(t *testing.T) {
	if os.Getenv("EASYRMM_TEST_HV_ACCOUNTS") != "1" {
		t.Skip("set EASYRMM_TEST_HV_ACCOUNTS=1 on a Windows computer with Hyper-V to make real accounts")
	}
	var b [3]byte
	_, _ = rand.Read(b[:])
	vmName := "hvci-ca-" + hex.EncodeToString(b[:])
	vmID := powershell(t, "(New-VM -Name '"+vmName+"' -MemoryStartupBytes 64MB -NoVHD -Generation 2).Id.ToString()")
	other := "hvci-other-" + hex.EncodeToString(b[:])
	powershell(t, "$p = New-Object System.Security.SecureString; foreach ($c in 'Zq9!kD3#vB7xW2mN5pL8tR4'.ToCharArray()) { $p.AppendChar($c) }; New-LocalUser -Name '"+other+"' -Password $p -Description 'not ours' | Out-Null")
	t.Cleanup(func() {
		powershell(t, "Get-LocalUser | Where-Object { $_.Name -like 'EasyRMM-C-*' -or $_.Name -eq '"+other+"' } | Remove-LocalUser -ErrorAction SilentlyContinue; Remove-VM -Name '"+vmName+"' -Force -ErrorAction SilentlyContinue")
	})
	acc := NewWindowsAccounts()
	ctx := context.Background()
	exists := func(name string) bool {
		return powershell(t, "if (Get-LocalUser -Name '"+name+"' -ErrorAction SilentlyContinue) { 'yes' } else { 'no' }") == "yes"
	}
	granted := func(name string) bool {
		return powershell(t, "if (@(Get-VMConnectAccess -VMId '"+vmID+"' | Where-Object { $_.UserName -like '*\\"+name+"' }).Count -gt 0) { 'yes' } else { 'no' }") == "yes"
	}
	make1 := func(expires time.Time) (string, []byte) {
		name, err := NewAccountName()
		if err != nil {
			t.Fatal(err)
		}
		pw, err := NewPassword()
		if err != nil {
			t.Fatal(err)
		}
		if ref := acc.Create(ctx, CreateRequest{User: name, Password: pw, VMID: vmID, Expires: expires}); ref != nil {
			t.Fatalf("create: %s", ref.Code)
		}
		return name, pw
	}

	// A made account exists, can sign in over the network with the made password, holds the grant for this VM, and is in no
	// administrators group.
	name, pw := make1(time.Now().Add(time.Hour))
	if !exists(name) || !granted(name) {
		t.Fatalf("exists %v granted %v", exists(name), granted(name))
	}
	if err := logsOn(name, pw); err != nil {
		t.Fatalf("the made account cannot sign in: %v", err)
	}
	if err := logsOn(name, []byte("not-the-password-1A!")); err == nil {
		t.Fatal("a wrong password signs in")
	}
	if g := powershell(t, "@(Get-LocalGroup | ForEach-Object { $n = $_.Name; foreach ($m in @(Get-LocalGroupMember -Group $n -ErrorAction SilentlyContinue)) { if ($m.Name -like '*\\"+name+"') { $n } } }) -join ','"); g != "Users" {
		t.Fatalf("groups: %q", g)
	}
	if d := powershell(t, "(Get-LocalUser -Name '"+name+"').Description"); !strings.HasPrefix(d, "EasyRMM console ") || len(d) > 48 {
		t.Fatalf("description %q", d)
	}
	for _, p := range []string{string(pw), string(pw[:12])} {
		if strings.Contains(powershell(t, "Get-LocalUser -Name '"+name+"' | Format-List * | Out-String"), p) {
			t.Fatal("the password is in the account's properties")
		}
	}
	// Removal takes the account and its grant, and is safe to repeat.
	if err := acc.Remove(ctx, name, vmID); err != nil {
		t.Fatal(err)
	}
	if exists(name) || granted(name) {
		t.Fatalf("after remove: exists %v granted %v", exists(name), granted(name))
	}
	if err := acc.Remove(ctx, name, vmID); err != nil {
		t.Fatalf("a second removal: %v", err)
	}
	if err := logsOn(name, pw); err == nil {
		t.Fatal("a removed account signs in")
	}

	// The dead-man. An account past its expiry goes on the next sweep; one of a running session, or not yet expired, stays; at
	// the agent's start every one goes. Another account stays whatever happens.
	past, _ := make1(time.Now().Add(-2 * time.Minute))
	keep, _ := make1(time.Now().Add(-2 * time.Minute))
	future, _ := make1(time.Now().Add(time.Hour))
	removed, err := acc.Sweep(ctx, false, []string{keep})
	if err != nil {
		t.Fatal(err)
	}
	if exists(past) || granted(past) || !exists(keep) || !exists(future) || !exists(other) {
		t.Fatalf("after the timer's sweep: past %v keep %v future %v other %v (removed %v)", exists(past), exists(keep), exists(future), exists(other), removed)
	}
	if _, err := acc.Sweep(ctx, true, nil); err != nil {
		t.Fatal(err)
	}
	if exists(keep) || exists(future) || granted(future) || !exists(other) {
		t.Fatalf("after the start's sweep: keep %v future %v other %v", exists(keep), exists(future), exists(other))
	}
}
