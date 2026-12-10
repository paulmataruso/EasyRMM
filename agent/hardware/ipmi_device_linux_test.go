//go:build linux

package hardware

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
	"unsafe"

	"golang.org/x/sys/unix"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// kernelBMC stands in for the kernel's IPMI driver: it replaces the ioctl
// call, and answers a send by making the pipe the "device" readable.
type kernelBMC struct {
	t      *testing.T
	wr     *os.File
	sent   []ipmiMsg
	data   [][]byte
	script []func(rcv *ipmiRecv, buf []byte) unix.Errno
	step   int
	// sendErr fails the send ioctl.
	sendErr unix.Errno
	id      int
}

func newKernelBMC(t *testing.T) (*kernelBMC, *ipmiDevice) {
	t.Helper()
	rd, wr, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = rd.Close(); _ = wr.Close() })
	k := &kernelBMC{t: t, wr: wr}
	fd := int(rd.Fd())
	old := ioctl
	ioctl = func(f int, req uintptr, arg unsafe.Pointer) (uintptr, unix.Errno) {
		if f != fd {
			return old(f, req, arg)
		}
		switch req {
		case ipmiSendCommand:
			if k.sendErr != 0 {
				return 0, k.sendErr
			}
			r := (*ipmiReq)(arg)
			k.id = r.msgid
			k.sent = append(k.sent, r.msg)
			var d []byte
			if r.msg.dataLen > 0 {
				d = append(d, unsafe.Slice(r.msg.data, int(r.msg.dataLen))...)
			}
			k.data = append(k.data, d)
			if r.addrLen != uint32(unsafe.Sizeof(ipmiAddr{})) || r.addr.addrType != ipmiSystemInterfaceAddrType || r.addr.channel != ipmiBMCChannel {
				k.t.Errorf("address %+v length %d", r.addr, r.addrLen)
			}
			_, _ = wr.Write([]byte{1})
			return 0, 0
		case ipmiReceiveTrnc:
			rcv := (*ipmiRecv)(arg)
			buf := unsafe.Slice(rcv.msg.data, int(rcv.msg.dataLen))
			if k.step >= len(k.script) {
				k.t.Fatalf("an unexpected receive")
			}
			f := k.script[k.step]
			k.step++
			return 0, f(rcv, buf)
		}
		k.t.Errorf("an unexpected ioctl %#x", req)
		return 0, unix.ENOTTY
	}
	t.Cleanup(func() { ioctl = old })
	return k, &ipmiDevice{fd: fd}
}

// reply answers the pending request with a response whose data (after its
// completion code) is body.
func (k *kernelBMC) reply(recvType int32, id int, cc byte, body ...byte) func(rcv *ipmiRecv, buf []byte) unix.Errno {
	return func(rcv *ipmiRecv, buf []byte) unix.Errno {
		rcv.recvType = recvType
		rcv.msgid = id
		if id == 0 {
			rcv.msgid = k.id
		}
		n := copy(buf, append([]byte{cc}, body...))
		rcv.msg.dataLen = uint16(n)
		return 0
	}
}

func TestIPMIDeviceRoundTrip(t *testing.T) {
	k, d := newKernelBMC(t)
	k.script = []func(*ipmiRecv, []byte) unix.Errno{
		// An event the controller sent, and an answer to another request, are
		// skipped; a retry-able error is retried.
		k.reply(2, 0, 0, 9),
		k.reply(ipmiResponseRecvType, 12345, 0, 9),
		func(*ipmiRecv, []byte) unix.Errno { return unix.EAGAIN },
		k.reply(ipmiResponseRecvType, 0, 0, 0xaa, 0xbb),
	}
	got, err := d.do(netfnApp, cmdGetDeviceID, []byte{7})
	if err != nil || string(got) != "\xaa\xbb" {
		t.Fatalf("%x %v", got, err)
	}
	if len(k.sent) != 1 || k.sent[0].netfn != netfnApp || k.sent[0].cmd != cmdGetDeviceID || string(k.data[0]) != "\x07" {
		t.Errorf("sent %+v %x", k.sent, k.data)
	}
	// A request with no data sends none.
	k.script = append(k.script, k.reply(ipmiResponseRecvType, 0, 0))
	if got, err = d.do(netfnSensor, cmdGetSensorRead, nil); err != nil || len(got) != 0 || k.sent[1].dataLen != 0 {
		t.Errorf("%x %v %+v", got, err, k.sent[1])
	}
}

func TestIPMIDeviceFailures(t *testing.T) {
	k, d := newKernelBMC(t)
	// A completion code is an error with the code.
	k.script = []func(*ipmiRecv, []byte) unix.Errno{k.reply(ipmiResponseRecvType, 0, 0xc5)}
	var ie *ipmiError
	if _, err := d.do(netfnStorage, cmdGetSDR, nil); !errors.As(err, &ie) || ie.code != 0xc5 {
		t.Errorf("completion code: %v", err)
	}
	// A response with no data at all is a bad length.
	k.script = []func(*ipmiRecv, []byte) unix.Errno{func(rcv *ipmiRecv, _ []byte) unix.Errno {
		rcv.recvType, rcv.msgid, rcv.msg.dataLen = ipmiResponseRecvType, k.id, 0
		return 0
	}}
	k.step = 0
	if _, err := d.do(netfnApp, cmdGetDeviceID, nil); err == nil {
		t.Error("a response of no bytes")
	}
	// The kernel refuses the receive.
	k.script = []func(*ipmiRecv, []byte) unix.Errno{func(*ipmiRecv, []byte) unix.Errno { return unix.EIO }}
	k.step = 0
	if _, err := d.do(netfnApp, cmdGetDeviceID, nil); err == nil {
		t.Error("a failing receive")
	}
	// The kernel refuses the send.
	k.sendErr = unix.EIO
	if _, err := d.do(netfnApp, cmdGetDeviceID, nil); err == nil {
		t.Error("a failing send")
	}
	k.sendErr = 0
	if _, err := d.do(netfnApp, cmdGetDeviceID, make([]byte, ipmiMaxData+1)); err == nil {
		t.Error("a request that is too long")
	}
}

func TestIPMIDeviceTimesOut(t *testing.T) {
	_, d := newKernelBMC(t)
	rd, wr, err := os.Pipe() // nothing is ever written: the controller is silent
	if err != nil {
		t.Fatal(err)
	}
	defer rd.Close()
	defer wr.Close()
	silent := &ipmiDevice{fd: int(rd.Fd())}
	old := ipmiWait
	ipmiWait = 30 * time.Millisecond
	defer func() { ipmiWait = old }()
	// The kernel accepts the send; the device never becomes readable.
	oldIoctl := ioctl
	ioctl = func(int, uintptr, unsafe.Pointer) (uintptr, unix.Errno) { return 0, 0 }
	defer func() { ioctl = oldIoctl }()
	if _, err := silent.do(netfnApp, cmdGetDeviceID, nil); err == nil {
		t.Error("a silent controller answered")
	}
	_ = d
}

func TestOpenIPMIAndClose(t *testing.T) {
	// Where this machine has the device, it opens; where not, it says it is
	// not there (the reason the section gives is "no IPMI device").
	c, err := openIPMI()
	if err == nil {
		c.close()
		return
	}
	if !os.IsNotExist(err) && !errors.Is(err, unix.EACCES) && !errors.Is(err, unix.EPERM) {
		t.Errorf("%v", err)
	}
	// close of a descriptor is harmless.
	f, _ := os.Open(os.DevNull)
	(&ipmiDevice{fd: int(f.Fd())}).close()
}

// fakeToolDir is a directory for a fake program, removed when the test ends. A machine test VM's filesystem answered the removal
// of a script that had just been run with "bad file descriptor" now and then, after the program had ended (t.TempDir failed the
// test for it). The removal is tried again a few times, and a directory that cannot be removed is left to the system's
// cleaning of its temporary folder: the test is about the reading of smartctl's answer, not about the filesystem.
func fakeToolDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("", "fake-smartctl-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		for i := 0; i < 5; i++ {
			if os.RemoveAll(dir) == nil {
				return
			}
			time.Sleep(50 * time.Millisecond)
		}
		t.Logf("the fake program's folder %s was not removed", dir)
	})
	return dir
}

// waitForFakeChildren makes the test wait, before the temporary directory is removed, until no process is still running
// a script from it (the fake smartctl, its shell and what the shell started). The directory's removal then never races a
// child that still holds one of its files, which showed as "bad file descriptor" in the cleanup. Cleanups run last in,
// first out, and fakeToolDir registered its removal first, so this one runs before it.
func waitForFakeChildren(t *testing.T, dir string) {
	t.Helper()
	t.Cleanup(func() {
		deadline := time.Now().Add(10 * time.Second)
		for time.Now().Before(deadline) {
			if !anyProcessUses(dir) {
				return
			}
			time.Sleep(10 * time.Millisecond)
		}
		t.Errorf("a process was still running a script of %s", dir)
	})
}

// anyProcessUses says whether a running process has dir in its command line or holds a file in it open.
func anyProcessUses(dir string) bool {
	procs, _ := filepath.Glob("/proc/[0-9]*")
	for _, p := range procs {
		if cmd, err := os.ReadFile(filepath.Join(p, "cmdline")); err == nil && strings.Contains(string(cmd), dir) {
			return true
		}
		fds, _ := filepath.Glob(filepath.Join(p, "fd", "*"))
		for _, fd := range fds {
			if target, err := os.Readlink(fd); err == nil && strings.HasPrefix(target, dir) {
				return true
			}
		}
	}
	return false
}

// A fake smartctl on the PATH: found, and run with the fixed arguments; its
// exit status is the drive's, its JSON is read.
func TestRunSmartctlWithAFakeOne(t *testing.T) {
	dir := fakeToolDir(t)
	script := "#!/bin/sh\necho \"$@\" > " + filepath.Join(dir, "args") + "\ncat <<'EOF'\n" + smartctlATA + "\nEOF\nexit 8\n"
	if err := os.WriteFile(filepath.Join(dir, "smartctl"), []byte(script), 0o700); err != nil { //nolint:gosec // a test script
		t.Fatal(err)
	}
	waitForFakeChildren(t, dir)
	t.Setenv("PATH", dir+":/usr/bin:/bin")
	path := findSmartctl()
	if path != filepath.Join(dir, "smartctl") {
		t.Fatalf("found %q", path)
	}
	out, exit, err := runSmartctl(path)(t.Context(), "/dev/sdb")
	if err != nil || exit != 8 {
		t.Fatalf("exit %d err %v", exit, err)
	}
	h, perr := parseSmartctl(out, exit)
	if perr != nil || h.State != agentproto.FactRead || h.Route != smartctlRoute {
		t.Errorf("%v %+v", perr, h)
	}
	args, _ := os.ReadFile(filepath.Join(dir, "args"))
	if string(args) != "--json=c -n standby -i -H -A -l selftest /dev/sdb\n" {
		t.Errorf("arguments %q", args)
	}
	// The whole reader goes through it for a disk it could not read.
	r := &Reader{now: func() time.Time { return time.Unix(1700000000, 0) }}
	rep := agentproto.HardwareReport{Disks: []agentproto.DiskHealth{{Name: "sdb", Model: "M", Serial: "S", State: agentproto.FactUnavailable, Reason: agentproto.ReasonUSBBridge}}}
	r.useSmartctl(t.Context(), &rep)
	if d := rep.Disks[0]; d.State != agentproto.FactRead || d.Route != smartctlRoute || d.Model != "M" {
		t.Errorf("%+v", d)
	}
	// With no smartctl installed, nothing is asked.
	t.Setenv("PATH", t.TempDir())
	if p := findSmartctl(); p != "" && p != "/usr/sbin/smartctl" && p != "/usr/local/sbin/smartctl" && p != "/sbin/smartctl" && p != "/usr/bin/smartctl" && p != "/usr/local/bin/smartctl" {
		t.Errorf("found %q", p)
	}
	// A command that cannot run is an error, not a reading.
	if _, _, err := runSmartctl(filepath.Join(dir, "nothing"))(t.Context(), "/dev/sdb"); err == nil {
		t.Error("a missing command ran")
	}
}

func TestFirstNum(t *testing.T) {
	a, b := int64(1), int64(2)
	if firstNum(&a, &b) != &a || firstNum(nil, &b) != &b || firstNum(nil, nil) != nil {
		t.Error("firstNum")
	}
}
