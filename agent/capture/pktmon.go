package capture

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Windows capture uses pktmon, which is part of Windows 10 1809, Server 2019
// and later. Syntax checked against Microsoft's documentation and on Windows
// Server 2025: "pktmon start --capture --comp <nics|id> --pkt-size <bytes>
// --file-name <file> --file-size <MB> --log-mode circular", "pktmon stop",
// "pktmon etl2pcap <etl> --out <pcapng>".

var (
	packetsTotal = regexp.MustCompile(`(?m)^\s*Packets total:\s*(\d+)`)
	// nicRow is a row of "pktmon list": component id, MAC address, name.
	nicRow = regexp.MustCompile(`^\s*(\d+)\s+([0-9A-Fa-f]{2}(?:-[0-9A-Fa-f]{2}){5})\s+(\S.*?)\s*$`)
)

func (m *Manager) pktmonPath() string {
	if m.Pktmon != "" {
		return m.Pktmon
	}
	root := os.Getenv("SystemRoot")
	if root == "" {
		root = `C:\Windows`
	}
	return filepath.Join(root, "System32", "pktmon.exe")
}

// pk runs pktmon with a time limit of its own, so that stopping and cleaning
// up still work when the capture's context has ended.
func (m *Manager) pk(parent context.Context, limit time.Duration, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(parent, limit)
	defer cancel()
	out, err := exec.CommandContext(ctx, m.pktmonPath(), args...).CombinedOutput() //nolint:gosec // pktmon from System32 with arguments the agent built and checked
	return string(out), err
}

// filterArgs are the "pktmon filter add" calls of the simple fields.
func filterArgs(p agentproto.CaptureRunParams) [][]string {
	if p.Host == "" && p.Port == 0 && p.Protocol == "" {
		return nil
	}
	build := func(proto string) []string {
		a := []string{"filter", "add", "EasyRMM"}
		if p.Host != "" {
			a = append(a, "-i", p.Host)
		}
		if p.Port != 0 {
			a = append(a, "-p", strconv.Itoa(p.Port))
		}
		if proto != "" {
			a = append(a, "-t", proto)
		}
		return a
	}
	switch p.Protocol {
	case "tcp":
		return [][]string{build("TCP")}
	case "udp":
		return [][]string{build("UDP")}
	case "icmp":
		return [][]string{build("ICMP"), build("ICMPv6")}
	}
	return [][]string{build("")}
}

func (m *Manager) runPktmon(ctx context.Context, dir string, p agentproto.CaptureRunParams) (captured, error) {
	bg := context.Background()
	st, err := m.pk(bg, 20*time.Second, "status")
	if err != nil && st == "" {
		return captured{}, errors.New("pktmon is not available on this computer (it is part of Windows 10 version 1809, Windows Server 2019 and later)")
	}
	if !strings.Contains(strings.ToLower(st), "not running") {
		return captured{}, errors.New("another Packet Monitor capture is already running on this computer; stop it with \"pktmon stop\" and try again")
	}
	etl, pcap := filepath.Join(dir, "capture.etl"), filepath.Join(dir, "capture.pcapng")
	_, _ = m.pk(bg, 20*time.Second, "filter", "remove")
	cleanup := func() {
		_, _ = m.pk(bg, 60*time.Second, "stop")
		_, _ = m.pk(bg, 20*time.Second, "filter", "remove")
	}
	for _, a := range filterArgs(p) {
		if out, err := m.pk(bg, 20*time.Second, a...); err != nil {
			return captured{}, fmt.Errorf("pktmon refused the filter: %s", firstLine(out))
		}
	}
	comp := "nics"
	if p.Interface != "" {
		comp = p.Interface
	}
	mb := (p.MaxBytes + (1 << 20) - 1) >> 20
	start := []string{"start", "--capture", "--comp", comp, "--pkt-size", strconv.Itoa(p.SnapLen),
		"--file-name", etl, "--file-size", strconv.FormatInt(mb, 10), "--log-mode", "circular"}
	if out, err := m.pk(bg, 30*time.Second, start...); err != nil {
		cleanup()
		return captured{}, fmt.Errorf("pktmon did not start: %s", firstLine(out))
	}
	stopped := false
	defer func() {
		if !stopped {
			cleanup()
		}
	}()
	// The size limit is the log's own: a circular log of at most the limit keeps the newest packets.
	why := m.watch(ctx, p.CaptureID, p, nil, nil)
	if out, err := m.pk(bg, 120*time.Second, "stop"); err != nil {
		return captured{}, fmt.Errorf("pktmon did not stop: %s", firstLine(out))
	}
	stopped = true
	_, _ = m.pk(bg, 20*time.Second, "filter", "remove")
	out, err := m.pk(bg, 10*time.Minute, "etl2pcap", etl, "--out", pcap)
	if err != nil {
		return captured{}, fmt.Errorf("pktmon could not convert the capture: %s", firstLine(out))
	}
	_ = os.Remove(etl)
	res := captured{file: pcap, ended: why}
	if mm := packetsTotal.FindStringSubmatch(out); mm != nil {
		res.packets, _ = strconv.ParseInt(mm[1], 10, 64)
	}
	if st, err := os.Stat(pcap); err != nil || res.packets == 0 && st.Size() <= 200 {
		return captured{}, errors.New("no packets were captured; the filter or the interface matched no traffic")
	}
	return res, nil
}

// parsePktmonList reads the network adapters of "pktmon list".
func parsePktmonList(out string) []agentproto.CaptureInterface {
	var list []agentproto.CaptureInterface
	for _, l := range strings.Split(out, "\n") {
		if mm := nicRow.FindStringSubmatch(strings.TrimRight(l, "\r")); mm != nil {
			list = append(list, agentproto.CaptureInterface{ID: mm[1], Name: mm[3], Description: "MAC " + strings.ToLower(strings.ReplaceAll(mm[2], "-", ":")), Up: true})
		}
	}
	return list
}
