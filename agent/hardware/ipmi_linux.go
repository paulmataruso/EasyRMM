//go:build linux

package hardware

import (
	"errors"
	"fmt"
	"runtime"
	"slices"
	"sync/atomic"
	"time"
	"unsafe"

	"golang.org/x/sys/unix"
)

// Linux's IPMI device (linux/ipmi.h): a character device the kernel's
// ipmi_devintf driver makes, here asked for the system interface (the
// controller itself) only.

const (
	ipmiSystemInterfaceAddrType = 0x0c
	ipmiBMCChannel              = 0xf
	ipmiResponseRecvType        = 1
	ipmiMaxData                 = 272
)

// ipmiAddr is struct ipmi_system_interface_addr.
type ipmiAddr struct {
	addrType int32
	channel  int16
	lun      uint8
	_        uint8
}

// ipmiMsg is struct ipmi_msg.
type ipmiMsg struct {
	netfn   uint8
	cmd     uint8
	dataLen uint16
	data    *byte
}

// ipmiReq is struct ipmi_req.
type ipmiReq struct {
	addr    *ipmiAddr
	addrLen uint32
	msgid   int
	msg     ipmiMsg
}

// ipmiRecv is struct ipmi_recv.
type ipmiRecv struct {
	recvType int32
	addr     *byte
	addrLen  uint32
	msgid    int
	msg      ipmiMsg
}

// ioc builds an ioctl number as the kernel's _IOC does on every
// architecture EasyRMM builds for that shares x86's layout (amd64, arm64,
// 386 and arm): direction in bits 30 and up, size in 16 to 29.
func ioc(dir, nr, size uintptr) uintptr { return dir<<30 | size<<16 | 'i'<<8 | nr }

var (
	// IPMICTL_SEND_COMMAND is _IOR('i', 13, struct ipmi_req) and
	// IPMICTL_RECEIVE_MSG_TRUNC _IOWR('i', 11, struct ipmi_recv).
	ipmiSendCommand = ioc(2, 13, unsafe.Sizeof(ipmiReq{}))
	ipmiReceiveTrnc = ioc(3, 11, unsafe.Sizeof(ipmiRecv{}))
)

type ipmiDevice struct {
	fd    int
	msgid atomic.Int64
}

// openIPMI opens the first IPMI device the kernel made.
func openIPMI() (ipmiConn, error) {
	var last error
	for _, p := range []string{"/dev/ipmi0", "/dev/ipmi/0", "/dev/ipmidev/0"} {
		fd, err := unix.Open(p, unix.O_RDWR|unix.O_CLOEXEC, 0)
		if err == nil {
			return &ipmiDevice{fd: fd}, nil
		}
		if !errors.Is(err, unix.ENOENT) {
			last = err
		}
	}
	if last != nil {
		return nil, last
	}
	return nil, unix.ENOENT
}

func (d *ipmiDevice) close() { _ = unix.Close(d.fd) }

// ipmiWait is how long a request waits for its response; a variable so that
// a test need not wait it out.
var ipmiWait = 5 * time.Second

// do sends one request and waits, up to ipmiWait, for its response.
func (d *ipmiDevice) do(netfn, cmd byte, data []byte) ([]byte, error) {
	if len(data) > ipmiMaxData {
		return nil, errors.New("IPMI: request too long")
	}
	id := int(d.msgid.Add(1))
	// Everything the kernel is given an address of is on the heap and pinned
	// for the call, as the NVMe command's is.
	var pin runtime.Pinner
	defer pin.Unpin()
	addr := &ipmiAddr{addrType: ipmiSystemInterfaceAddrType, channel: ipmiBMCChannel}
	req := &ipmiReq{addr: addr, addrLen: uint32(unsafe.Sizeof(*addr)), msgid: id, msg: ipmiMsg{netfn: netfn, cmd: cmd, dataLen: uint16(len(data))}} //nolint:gosec // at most ipmiMaxData, checked above
	pin.Pin(addr)
	pin.Pin(req)
	if len(data) > 0 {
		out := slices.Clone(data)
		pin.Pin(&out[0])
		req.msg.data = &out[0]
	}
	if _, errno := ioctl(d.fd, ipmiSendCommand, unsafe.Pointer(req)); errno != 0 { //nolint:gosec // the kernel's struct, pinned
		return nil, fmt.Errorf("IPMI send: %w", errno)
	}
	deadline := time.Now().Add(ipmiWait)
	for {
		left := time.Until(deadline)
		if left <= 0 {
			return nil, errors.New("IPMI: the controller did not answer in time")
		}
		fds := []unix.PollFd{{Fd: int32(d.fd), Events: unix.POLLIN}} //nolint:gosec // a file descriptor
		if n, err := unix.Poll(fds, int(left.Milliseconds())); err != nil && !errors.Is(err, unix.EINTR) {
			return nil, fmt.Errorf("IPMI poll: %w", err)
		} else if n <= 0 {
			continue
		}
		from := &ipmiAddr{}
		buf := make([]byte, ipmiMaxData)
		rcv := &ipmiRecv{addr: (*byte)(unsafe.Pointer(from)), addrLen: uint32(unsafe.Sizeof(*from)), //nolint:gosec // the kernel's address buffer
			msg: ipmiMsg{dataLen: uint16(len(buf)), data: &buf[0]}} //nolint:gosec // ipmiMaxData, 272
		pin.Pin(from)
		pin.Pin(rcv)
		pin.Pin(&buf[0])
		if _, errno := ioctl(d.fd, ipmiReceiveTrnc, unsafe.Pointer(rcv)); errno != 0 { //nolint:gosec // the kernel's struct, pinned
			if errno == unix.EAGAIN || errno == unix.EINTR {
				continue
			}
			return nil, fmt.Errorf("IPMI receive: %w", errno)
		}
		if rcv.recvType != ipmiResponseRecvType || rcv.msgid != id {
			continue // an event or an answer to another request
		}
		n := int(rcv.msg.dataLen)
		if n < 1 || n > len(buf) {
			return nil, errors.New("IPMI: a bad response length")
		}
		if buf[0] != 0 {
			return nil, &ipmiError{code: buf[0]}
		}
		return buf[1:n], nil
	}
}
