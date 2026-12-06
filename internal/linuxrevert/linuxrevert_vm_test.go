//go:build vm

package linuxrevert_test

import (
	"context"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/linuxrevert"
	"github.com/paulmataruso/easyrmm/internal/vmtest"
)

// TestRevertOnMachines arms a change with a harmless test file on each image
// chosen by EASYRMM_VM_IMAGE (internal/vmtest) and proves the three promises
// of keep-or-revert on a real systemd:
//
//   - nothing keeps it: the timer reverts it at the deadline, with no agent;
//   - the machine restarts inside the window: the change is still armed after
//     the boot, and the timer still reverts it;
//   - the machine is off across the deadline: after the boot, the revert runs.
//
// The change is a file under /root; no firewall or sshd setting is touched.
// Run it with `make test-vm`.
func TestRevertOnMachines(t *testing.T) {
	for _, image := range vmtest.Selected(t) {
		t.Run(image, func(t *testing.T) {
			t.Parallel()
			revertOnMachine(t, image)
		})
	}
}

const (
	vmOp     = "5a5a5a5a-1111-4111-8111-5a5a5a5a5a5a"
	vmTarget = "/root/easyrmm-revert-test"
	vmWindow = 60
)

// armTestChange arms a change of vmTarget, which is absent, and then writes it.
func armTestChange(t *testing.T, vm *vmtest.VM, op string) {
	t.Helper()
	out := vmRun(t, vm, linuxrevert.Script("rm -f "+vmTarget+"\nrv_arm "+op+" vmtest 60 sshd "+vmTarget+"\necho changed >"+vmTarget))
	if r, ok := linuxrevert.ParseResult(out); !ok || r.Code != "armed" {
		t.Fatalf("arm:\n%s", out)
	}
}

func vmRun(t *testing.T, vm *vmtest.VM, script string) string {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Minute)
	defer cancel()
	stdout, stderr, exit, err := vm.Run(ctx, script)
	if err != nil {
		t.Fatal(err)
	}
	if exit != 0 {
		t.Fatalf("exit %d: %s%s", exit, stdout, stderr)
	}
	return string(stdout)
}

// waitState waits for the change's state word.
func waitState(t *testing.T, vm *vmtest.VM, op, want string, within time.Duration) {
	t.Helper()
	deadline := time.Now().Add(within)
	var got string
	for time.Now().Before(deadline) {
		got = strings.TrimSpace(vmRun(t, vm, "cat /var/lib/easyrmm-change/"+op+"/state 2>/dev/null; true"))
		if got == want {
			return
		}
		time.Sleep(5 * time.Second)
	}
	t.Fatalf("change %s is %q, want %q after %s\n%s", op, got, want, within,
		vmRun(t, vm, "journalctl -u 'easyrmm-change-*' --no-pager 2>&1 | tail -n 30; systemctl list-timers --all --no-pager | head -n 20"))
}

func revertOnMachine(t *testing.T, image string) {
	vm := vmtest.Boot(t, image, vmtest.Options{})
	ctx := t.Context()

	// 1. Nobody keeps it: the timer reverts it.
	armTestChange(t, vm, vmOp)
	if out := vmRun(t, vm, "systemctl list-timers --all --no-pager | grep -c easyrmm-change-5a5a5a5a"); strings.TrimSpace(out) == "0" {
		t.Fatal("the timer is not listed")
	}
	waitState(t, vm, vmOp, "reverted", 3*time.Minute)
	if out := vmRun(t, vm, "test ! -e "+vmTarget+" && echo gone"); strings.TrimSpace(out) != "gone" {
		t.Errorf("the changed file is still there after the revert")
	}
	// The state word is written just before the revert removes its own units, so wait for them to go.
	if out := vmRun(t, vm, "for i in $(seq 1 30); do ls /etc/systemd/system/easyrmm-change-* >/dev/null 2>&1 || break; sleep 1; done; ls /etc/systemd/system/easyrmm-change-* 2>/dev/null | wc -l"); strings.TrimSpace(out) != "0" {
		t.Errorf("units are left: %s", out)
	}

	// 2. A restart inside the window: still armed after the boot; the timer reverts it.
	const op2 = "6b6b6b6b-2222-4222-8222-6b6b6b6b6b6b"
	armTestChange(t, vm, op2)
	if err := vm.Restart(ctx); err != nil {
		t.Fatal(err)
	}
	waitState(t, vm, op2, "reverted", 4*time.Minute)
	if out := vmRun(t, vm, "test ! -e "+vmTarget+" && echo gone"); strings.TrimSpace(out) != "gone" {
		t.Errorf("after a restart inside the window, the changed file is still there")
	}

	// 3. Off across the deadline: the revert runs after the boot.
	const op3 = "7c7c7c7c-3333-4333-8333-7c7c7c7c7c7c"
	armTestChange(t, vm, op3)
	if err := vm.PowerOff(ctx, (vmWindow+30)*time.Second); err != nil {
		t.Fatal(err)
	}
	if err := vm.Start(ctx); err != nil {
		t.Fatal(err)
	}
	waitState(t, vm, op3, "reverted", 3*time.Minute)
	if out := vmRun(t, vm, "test ! -e "+vmTarget+" && echo gone"); strings.TrimSpace(out) != "gone" {
		t.Errorf("after the machine was off across the deadline, the changed file is still there")
	}
	if out := vmRun(t, vm, "ls /var/lib/systemd/timers/stamp-easyrmm-change-* 2>/dev/null | wc -l"); strings.TrimSpace(out) != "0" {
		t.Errorf("stamp files are left: %s", out)
	}
}
