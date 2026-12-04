package hardware

import (
	"fmt"
	"strings"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Hardware RAID controllers (ADR-0065, slice 8, amended 2026-12-04). The agent
// reports what StorCLI or PERCCLI said, in the tool's own words; this file
// judges it with one table, as items.go does for the rest, so that a rule
// changes without an agent update.
//
// Rows: kind raid_controller (key "" is the section, key "c0" a controller),
// raid_volume (key "c0:0/0") and raid_drive (key "c0:252:0"). A failing volume
// or drive carries metric 1 (0 otherwise), which the hardware_errors alert
// counts.

// Kinds of hardware RAID item.
const (
	KindRAIDController = "raid_controller"
	KindRAIDVolume     = "raid_volume"
	KindRAIDDrive      = "raid_drive"
)

// controllerStatus judges the controller's own status word.
func controllerStatus(s string) (state, detail string) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "optimal":
		return StateHealthy, ""
	case "partially degraded":
		return StateWarning, "The controller says it is partially degraded."
	case "degraded", "failed", "offline":
		return StateFailing, "The controller says it is " + strings.ToLower(txt(s)) + "."
	}
	return StateWarning, "The controller's status, " + txt(s) + ", is one EasyRMM does not know."
}

// batteryWarns reports whether a battery or cache vault state, in the
// controller's words, is a fault. Optimal, operational, learning and charging
// are normal.
func batteryWarns(s string) bool {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "", "-", "optimal", "operational", "learning", "charging", "n/a":
		return false
	}
	return true
}

func judgeRAIDController(c agentproto.RAIDController) Item {
	key := fmt.Sprintf("c%d", clampInt(c.Index))
	it := Item{Kind: KindRAIDController, Key: key, Label: txt(c.Model), Facts: map[string]any{
		"index": clampInt(c.Index), "model": txt(c.Model), "status": txt(c.Status), "battery": txt(c.Battery),
		"memoryCorrectable": c.MemoryCorrectable, "memoryUncorrectable": c.MemoryUncorrectable,
		"volumes": len(c.Volumes), "drives": len(c.Drives),
	}}
	if it.Label == "" {
		it.Label = "Controller " + key[1:]
	}
	it.State, it.Detail = controllerStatus(c.Status)
	if c.MemoryUncorrectable > 0 {
		it.State, it.Detail = StateFailing, fmt.Sprintf("The controller's cache has %d uncorrectable memory errors.", c.MemoryUncorrectable)
	} else if it.State == StateHealthy && batteryWarns(c.Battery) {
		it.State, it.Detail = StateWarning, "The controller's battery or cache vault is "+strings.ToLower(txt(c.Battery))+"."
	}
	return it
}

func judgeRAIDVolume(ctl int, v agentproto.RAIDVolume) Item {
	it := Item{Kind: KindRAIDVolume, Key: fmt.Sprintf("c%d:%s", clampInt(ctl), txt(v.ID)), Label: fmt.Sprintf("Virtual drive %s", txt(v.ID)),
		Facts: map[string]any{"controller": clampInt(ctl), "type": txt(v.Type), "state": txt(v.State), "size": txt(v.Size)}}
	zero, one := 0.0, 1.0
	it.Metric = &zero
	switch strings.ToLower(strings.TrimSpace(v.State)) {
	case "optl":
		it.State = StateHealthy
	case "pdgd":
		it.State, it.Detail = StateWarning, "Partially degraded: it still has redundancy, and a drive has failed."
	case "dgrd":
		it.State, it.Detail, it.Metric = StateFailing, "Degraded: a drive has failed and it has no redundancy left to spare.", &one
	case "ofln":
		it.State, it.Detail, it.Metric = StateFailing, "Offline: its data cannot be reached.", &one
	default:
		it.State, it.Detail = StateWarning, "Its state, "+txt(v.State)+", is one EasyRMM does not know."
	}
	return it
}

func judgeRAIDDrive(ctl int, d agentproto.RAIDDrive) Item {
	it := Item{Kind: KindRAIDDrive, Key: fmt.Sprintf("c%d:%s", clampInt(ctl), txt(d.Slot)), Label: "Drive " + txt(d.Slot), Facts: map[string]any{
		"controller": clampInt(ctl), "slot": txt(d.Slot), "state": txt(d.State), "size": txt(d.Size), "interface": txt(d.Interface),
		"media": txt(d.Media), "model": txt(d.Model), "mediaErrors": d.MediaErrors, "otherErrors": d.OtherErrors,
		"predictiveFailures": d.PredictiveFailures, "smartAlert": d.SMARTAlert,
	}}
	if m := txt(d.Model); m != "" {
		it.Label += " (" + m + ")"
	}
	zero, one := 0.0, 1.0
	it.Metric = &zero
	switch strings.ToLower(strings.TrimSpace(d.State)) {
	case "onln", "ugood", "ghs", "dhs", "jbod", "conf":
		it.State = StateHealthy
	case "rbld", "copyback", "cpybck":
		it.State, it.Detail = StateWarning, "The drive is rebuilding."
	case "offln", "ubad", "failed", "fail", "msng":
		it.State, it.Detail, it.Metric = StateFailing, "The controller reports the drive "+driveStateWords(d.State)+".", &one
	default:
		it.State, it.Detail = StateWarning, "Its state, "+txt(d.State)+", is one EasyRMM does not know."
	}
	// What the drive says of itself can only worsen a drive the controller
	// holds fine; it never improves one.
	if it.State == StateHealthy {
		switch {
		case d.PredictiveFailures > 0 || d.SMARTAlert:
			it.State, it.Detail = StateWarning, "The drive predicts that it will fail."
		case d.MediaErrors > 0:
			it.State, it.Detail = StateWarning, fmt.Sprintf("The drive has %d media errors.", d.MediaErrors)
		}
	}
	return it
}

func driveStateWords(s string) string {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "offln":
		return "offline"
	case "ubad":
		return "unconfigured bad"
	case "msng":
		return "missing"
	}
	return "failed"
}

// judgeHardwareRAID returns the items of a hardware RAID report: the section
// row and, where the tool was read, the controllers, virtual drives and
// physical drives. The kinds are all three, so that a controller taken out
// leaves nothing behind.
func judgeHardwareRAID(h *agentproto.HardwareRAIDReport) (items []Item, kinds []string) {
	sec := sectionItem(KindRAIDController, h.Section, map[string]any{"tool": txt(h.Tool)})
	items = []Item{sec}
	if readSection(sec) {
		for i, c := range h.Controllers {
			if i == agentproto.MaxRAIDControllers {
				break
			}
			items = append(items, judgeRAIDController(c))
			for k, v := range c.Volumes {
				if k == agentproto.MaxRAIDVolumes {
					break
				}
				items = append(items, judgeRAIDVolume(c.Index, v))
			}
			for k, d := range c.Drives {
				if k == agentproto.MaxRAIDDrives {
					break
				}
				items = append(items, judgeRAIDDrive(c.Index, d))
			}
		}
	}
	return items, []string{KindRAIDController, KindRAIDVolume, KindRAIDDrive}
}
