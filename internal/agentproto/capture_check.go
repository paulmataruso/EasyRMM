package agentproto

import (
	"errors"
	"fmt"
	"net/netip"
	"regexp"
	"strings"
)

var (
	captureIfaceName = regexp.MustCompile(`^[A-Za-z0-9_.:@-]{1,64}$`)
	captureHostName  = regexp.MustCompile(`^[A-Za-z0-9.-]{1,253}$`)
	captureCompID    = regexp.MustCompile(`^[0-9]{1,6}$`)
)

// CheckCapture validates the parameters of a capture for a platform. The
// agent checks them when it runs the job, and the server when a capture is asked for.
func CheckCapture(p CaptureRunParams, goos string) error {
	if _, err := captureUUIDLike(p.CaptureID); err != nil {
		return errors.New("the capture's id is not valid")
	}
	if p.DurationSeconds < CaptureMinSeconds || p.DurationSeconds > CaptureMaxSeconds {
		return fmt.Errorf("the duration must be %d seconds to %d minutes", CaptureMinSeconds, CaptureMaxSeconds/60)
	}
	if p.MaxBytes < CaptureMinBytes || p.MaxBytes > CaptureMaxBytes {
		return errors.New("the size limit must be 1 MiB to 1 GiB")
	}
	if p.SnapLen < 0 || p.SnapLen > 262144 {
		return errors.New("the snap length is not valid")
	}
	switch p.Protocol {
	case "", "tcp", "udp", "icmp":
	default:
		return errors.New("the protocol must be tcp, udp or icmp")
	}
	if p.Port < 0 || p.Port > 65535 {
		return errors.New("the port is not valid")
	}
	if goos == "windows" {
		if p.BPF != "" {
			return errors.New("a raw BPF filter works on Linux only; use the host, port and protocol fields")
		}
		if p.Interface != "" && !captureCompID.MatchString(p.Interface) {
			return errors.New("the interface is not valid")
		}
		if p.Host != "" && !captureIsIPOrCIDR(p.Host) {
			return errors.New("on Windows the host must be an IP address or a network such as 10.0.0.0/24")
		}
		return nil
	}
	if p.Interface == "" || !captureIfaceName.MatchString(p.Interface) || strings.HasPrefix(p.Interface, "-") {
		return errors.New("the interface is not valid")
	}
	if p.Host != "" && (!captureHostName.MatchString(p.Host) || strings.HasPrefix(p.Host, "-")) && !captureIsIPOrCIDR(p.Host) {
		return errors.New("the host is not valid")
	}
	if len(p.BPF) > 1024 || strings.ContainsAny(p.BPF, "\x00\r\n") {
		return errors.New("the capture filter is not valid")
	}
	if p.BPF != "" && (p.Host != "" || p.Port != 0 || p.Protocol != "") {
		return errors.New("give a capture filter or the host, port and protocol fields, not both")
	}
	return nil
}

func captureIsIPOrCIDR(s string) bool {
	if _, err := netip.ParseAddr(s); err == nil {
		return true
	}
	_, err := netip.ParsePrefix(s)
	return err == nil
}

func captureUUIDLike(s string) (string, error) {
	if len(s) != 36 {
		return "", errors.New("length")
	}
	for i, c := range s {
		switch {
		case i == 8 || i == 13 || i == 18 || i == 23:
			if c != '-' {
				return "", errors.New("dash")
			}
		case (c < '0' || c > '9') && (c < 'a' || c > 'f') && (c < 'A' || c > 'F'):
			return "", errors.New("hex")
		}
	}
	return s, nil
}
