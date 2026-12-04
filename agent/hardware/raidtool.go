package hardware

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Hardware RAID controllers through the maker's tool, where an operator
// installed it (ADR-0065, slice 8, amended 2026-12-04): Broadcom/LSI StorCLI
// (storcli64) and Dell PERCCLI (perccli64), which share one command language
// and one JSON answer. EasyRMM never installs the tool and sends it only the
// two commands below, both of which only show:
//
//	/call show all J            controllers, virtual drives, physical drives
//	/call/eall/sall show all J  each physical drive's error counters
//
// The tool's answers are parsed from fixtures taken from the makers' published
// samples (testdata), not from a controller EasyRMM could reach.

// raidWait bounds one run of the tool; a controller can be slow.
const raidWait = 60 * time.Second

// raidRunner runs the tool with fixed arguments and returns its output. nil
// finds the real one.
type raidRunner func(ctx context.Context, args ...string) ([]byte, error)

// raidToolNames are the tool's names, in the order tried; raidToolDirs the
// places a service's short PATH does not reach.
var (
	raidToolNames = []string{"storcli64", "perccli64", "storcli", "perccli"}
	raidToolDirs  = []string{
		"/opt/MegaRAID/storcli", "/opt/MegaRAID/perccli", "/usr/sbin", "/usr/local/sbin", "/usr/bin", "/usr/local/bin",
		`C:\Program Files\MegaRAID\storcli`, `C:\Program Files\Dell\PERCCLI`, `C:\Program Files\Dell\perccli`, `C:\Windows\System32`,
	}
)

// findRAIDTool returns the path of an installed tool, "" when none.
func findRAIDTool() string {
	for _, n := range raidToolNames {
		if p, err := exec.LookPath(n); err == nil {
			return p
		}
		for _, d := range raidToolDirs {
			for _, ext := range []string{"", ".exe"} {
				if m, err := filepath.Glob(filepath.Join(d, n+ext)); err == nil && len(m) == 1 {
					return m[0]
				}
			}
		}
	}
	return ""
}

func runRAIDTool(path string) raidRunner {
	return func(ctx context.Context, args ...string) ([]byte, error) {
		ctx, cancel := context.WithTimeout(ctx, raidWait)
		defer cancel()
		cmd := exec.CommandContext(ctx, path, args...) //nolint:gosec // fixed show arguments, the tool found by name
		var out bytes.Buffer
		cmd.Stdout = &out
		err := cmd.Run()
		var ee *exec.ExitError
		if errors.As(err, &ee) {
			// A nonzero status still carries JSON (a command status of Failure).
			return out.Bytes(), nil
		}
		return out.Bytes(), err
	}
}

// raidControllerBehind reports whether a disk sits behind a hardware RAID
// controller, which is the evidence that a tool is worth asking for.
func raidControllerBehind(rep *agentproto.HardwareReport) bool {
	for _, d := range rep.Disks {
		if d.Reason == agentproto.ReasonRAIDController {
			return true
		}
	}
	return false
}

// useRAIDTool fills the report's hardware RAID section: from the tool where
// one is installed; as unavailable (no_raid_tool) where a disk is behind a
// controller and there is none; not at all otherwise.
func (r *Reader) useRAIDTool(ctx context.Context, rep *agentproto.HardwareReport) {
	run := r.raidtool
	tool := "storcli64"
	if run == nil {
		path := findRAIDTool()
		if path == "" {
			if raidControllerBehind(rep) {
				rep.HardwareRAID = &agentproto.HardwareRAIDReport{Section: agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNoRAIDTool,
					Detail: "Install StorCLI (Broadcom) or PERCCLI (Dell) to read the controller."}}
			}
			return
		}
		run, tool = runRAIDTool(path), strings.TrimSuffix(strings.ToLower(filepath.Base(path)), ".exe")
	}
	out, err := run(ctx, "/call", "show", "all", "J")
	if err != nil {
		rep.HardwareRAID = &agentproto.HardwareRAIDReport{Tool: tool, Section: agentproto.Section{State: agentproto.FactUnknown, Reason: agentproto.ReasonIOError, Detail: clip(err.Error())}}
		return
	}
	ctls, err := parseRAIDShowAll(out)
	if err != nil {
		rep.HardwareRAID = &agentproto.HardwareRAIDReport{Tool: tool, Section: agentproto.Section{State: agentproto.FactUnknown, Reason: agentproto.ReasonBadAnswer, Detail: clip(err.Error())}}
		return
	}
	if len(ctls) > 0 {
		if det, err := run(ctx, "/call/eall/sall", "show", "all", "J"); err == nil {
			applyDriveDetails(ctls, det)
		}
	}
	rep.HardwareRAID = &agentproto.HardwareRAIDReport{Tool: tool, Section: agentproto.Section{State: agentproto.FactRead}, Controllers: ctls}
}

// raidCommandStatus is the envelope every controller's answer has.
type raidCommandStatus struct {
	Controller  int    `json:"Controller"`
	Status      string `json:"Status"`
	Description string `json:"Description"`
}

type raidShowAll struct {
	Controllers []struct {
		CommandStatus raidCommandStatus `json:"Command Status"`
		Data          struct {
			Basics struct {
				Controller int    `json:"Controller"`
				Model      string `json:"Model"`
			} `json:"Basics"`
			Status struct {
				ControllerStatus string          `json:"Controller Status"`
				MemCorrectable   json.RawMessage `json:"Memory Correctable Errors"`
				MemUncorrectable json.RawMessage `json:"Memory Uncorrectable Errors"`
			} `json:"Status"`
			VDs []struct {
				ID    string `json:"DG/VD"`
				Type  string `json:"TYPE"`
				State string `json:"State"`
				Size  string `json:"Size"`
			} `json:"VD LIST"`
			PDs []struct {
				Slot  string `json:"EID:Slt"`
				State string `json:"State"`
				Size  string `json:"Size"`
				Intf  string `json:"Intf"`
				Med   string `json:"Med"`
				Model string `json:"Model"`
			} `json:"PD LIST"`
			BBU   []struct{ State string } `json:"BBU_Info"`
			Cache []struct{ State string } `json:"Cachevault_Info"`
		} `json:"Response Data"`
	} `json:"Controllers"`
}

// raidCount reads a number the tool may print as a number or a string; -1 when it
// is neither.
func raidCount(raw json.RawMessage) int64 {
	if string(bytes.TrimSpace(raw)) == "null" {
		return -1
	}
	var n int64
	if json.Unmarshal(raw, &n) == nil {
		return n
	}
	var s string
	if json.Unmarshal(raw, &s) == nil {
		if v, err := strconv.ParseInt(strings.TrimSpace(s), 10, 64); err == nil {
			return v
		}
	}
	return -1
}

// parseRAIDShowAll reads `/call show all J`. A controller whose command
// status is not Success (the tool could not talk to it) is an error: nothing
// is guessed about it. No controllers is not an error: the list is empty.
func parseRAIDShowAll(out []byte) ([]agentproto.RAIDController, error) {
	var j raidShowAll
	if err := json.Unmarshal(out, &j); err != nil {
		return nil, errors.New("no JSON answer")
	}
	var ctls []agentproto.RAIDController
	for _, c := range j.Controllers {
		if c.CommandStatus.Status != "Success" {
			return nil, fmt.Errorf("controller %d: %s %s", c.CommandStatus.Controller, c.CommandStatus.Status, c.CommandStatus.Description)
		}
		if len(ctls) == agentproto.MaxRAIDControllers {
			break
		}
		d := c.Data
		ctl := agentproto.RAIDController{
			Index: c.CommandStatus.Controller, Model: clip(d.Basics.Model), Status: clip(d.Status.ControllerStatus),
			MemoryCorrectable: raidCount(d.Status.MemCorrectable), MemoryUncorrectable: raidCount(d.Status.MemUncorrectable),
		}
		switch {
		case len(d.Cache) > 0:
			ctl.Battery = clip(d.Cache[0].State)
		case len(d.BBU) > 0:
			ctl.Battery = clip(d.BBU[0].State)
		}
		for _, v := range d.VDs {
			if len(ctl.Volumes) == agentproto.MaxRAIDVolumes {
				break
			}
			ctl.Volumes = append(ctl.Volumes, agentproto.RAIDVolume{ID: clip(v.ID), Type: clip(v.Type), State: clip(v.State), Size: clip(v.Size)})
		}
		for _, p := range d.PDs {
			if len(ctl.Drives) == agentproto.MaxRAIDDrives {
				break
			}
			ctl.Drives = append(ctl.Drives, agentproto.RAIDDrive{Slot: clip(p.Slot), State: clip(p.State), Size: clip(p.Size), Interface: clip(p.Intf),
				Media: clip(p.Med), Model: clip(strings.TrimSpace(p.Model)), MediaErrors: -1, OtherErrors: -1, PredictiveFailures: -1})
		}
		ctls = append(ctls, ctl)
	}
	return ctls, nil
}

// driveDetail is the part of a drive's detailed answer that is read.
type driveDetail struct {
	Media      json.RawMessage `json:"Media Error Count"`
	Other      json.RawMessage `json:"Other Error Count"`
	Predictive json.RawMessage `json:"Predictive Failure Count"`
	Alert      string          `json:"S.M.A.R.T alert flagged by drive"`
}

// driveKey is "Drive /c0/e252/s0 - Detailed Information": the controller,
// enclosure and slot.
var driveKey = regexp.MustCompile(`^Drive /c(\d+)/e(\d+)/s(\d+) - Detailed Information$`)

// applyDriveDetails adds each drive's error counters from
// `/call/eall/sall show all J`. An answer it cannot read leaves the counters
// at -1: not known, never zero.
func applyDriveDetails(ctls []agentproto.RAIDController, out []byte) {
	var j struct {
		Controllers []struct {
			Data map[string]json.RawMessage `json:"Response Data"`
		} `json:"Controllers"`
	}
	if json.Unmarshal(out, &j) != nil {
		return
	}
	for _, c := range j.Controllers {
		for key, raw := range c.Data {
			m := driveKey.FindStringSubmatch(key)
			if m == nil {
				continue
			}
			var inner map[string]json.RawMessage
			if json.Unmarshal(raw, &inner) != nil {
				continue
			}
			var d driveDetail
			found := false
			for k, v := range inner {
				if strings.HasSuffix(k, " State") && json.Unmarshal(v, &d) == nil {
					found = true
				}
			}
			if !found {
				continue
			}
			ci, _ := strconv.Atoi(m[1])
			slot := m[2] + ":" + m[3]
			for i := range ctls {
				if ctls[i].Index != ci {
					continue
				}
				for k := range ctls[i].Drives {
					if ctls[i].Drives[k].Slot == slot {
						dr := &ctls[i].Drives[k]
						dr.MediaErrors, dr.OtherErrors, dr.PredictiveFailures = raidCount(d.Media), raidCount(d.Other), raidCount(d.Predictive)
						dr.SMARTAlert = strings.EqualFold(strings.TrimSpace(d.Alert), "Yes")
					}
				}
			}
		}
	}
}
