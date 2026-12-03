//go:build windows

package hardware

import (
	"runtime"
	"time"

	"golang.org/x/sys/windows"
)

// ioctlStorageProtocolCommand is IOCTL_STORAGE_PROTOCOL_COMMAND
// (CTL_CODE(IOCTL_STORAGE_BASE, 0x04F0, METHOD_BUFFERED, FILE_READ_ACCESS |
// FILE_WRITE_ACCESS)): an NVMe admin command that is not a query. Only the
// two commands of nvmeStartNames use it.
const ioctlStorageProtocolCommand = 0x2DD3C0

// protocolCallTimeout is how long the call is waited for; the command itself
// is accepted at once (the test runs inside the drive).
const protocolCallTimeout = (protocolCommandTimeout + 30) * time.Second

// startSelfTest starts an NVMe self-test: it opens the disk for reading and
// writing, as an ATA pass-through does, sends the command and waits for the
// controller's status. A call that does not return keeps its goroutine and
// its handle, and the job fails as timed out.
func (d *winNVMe) startSelfTest(c nvmeCommand) error {
	if err := checkNVMeStart(c); err != nil {
		return err
	}
	h, err := open(d.path, windows.GENERIC_READ|windows.GENERIC_WRITE, 0)
	if err != nil {
		return err
	}
	buf := nvmeStartCommand(c)
	type outcome struct {
		n   uint32
		err error
	}
	done := make(chan outcome, 1)
	go func() {
		var pin runtime.Pinner
		pin.Pin(&buf[0])
		n := uint32(len(buf)) //nolint:gosec // 144 bytes
		err := windows.DeviceIoControl(h, ioctlStorageProtocolCommand, &buf[0], n, &buf[0], n, &n, nil)
		runtime.KeepAlive(buf)
		pin.Unpin()
		_ = windows.CloseHandle(h)
		done <- outcome{n, err}
	}()
	select {
	case o := <-done:
		if o.err != nil {
			return callError("IOCTL_STORAGE_PROTOCOL_COMMAND", o.err)
		}
		return nvmeStartAnswer(buf, o.n)
	case <-time.After(protocolCallTimeout):
		return timedOut("the NVMe command did not return in %s", protocolCallTimeout)
	}
}
