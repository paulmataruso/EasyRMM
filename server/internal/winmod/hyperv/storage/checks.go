package storage

import (
	"path/filepath"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

func str(p map[string]any, k string) string { s, _ := p[k].(string); return s }

func ext(p string) string {
	return strings.ToLower(strings.TrimPrefix(filepath.Ext(strings.ReplaceAll(p, `\`, "/")), "."))
}

func isDisk(p string) bool { e := ext(p); return e == "vhd" || e == "vhdx" }

// checkCreate: a dynamic or fixed disk has a size, a differencing disk a parent and no size; the file is a .vhd or .vhdx.
func checkCreate(p map[string]any) error {
	if !isDisk(str(p, "path")) {
		return apperr.Invalid("params.path", "A virtual disk file ends in .vhdx or .vhd.")
	}
	_, hasSize := p["sizeMiB"]
	if str(p, "type") == "differencing" {
		if str(p, "parentPath") == "" {
			return apperr.Invalid("params.parentPath", "A differencing disk needs its parent disk.")
		}
		if !isDisk(str(p, "parentPath")) || ext(str(p, "parentPath")) != ext(str(p, "path")) {
			return apperr.Invalid("params.parentPath", "A differencing disk is the same kind of file as its parent.")
		}
		if hasSize {
			return apperr.Invalid("params.sizeMiB", "A differencing disk takes its size from its parent.")
		}
		return nil
	}
	if !hasSize {
		return apperr.Invalid("params.sizeMiB", "Give the size of the disk.")
	}
	if str(p, "parentPath") != "" {
		return apperr.Invalid("params.parentPath", "Only a differencing disk has a parent.")
	}
	return nil
}

// reserveCreate: a fixed disk writes its whole size; a dynamic or differencing one starts small.
func reserveCreate(p map[string]any) []winmod.Reservation {
	n, _ := p["sizeMiB"].(int64)
	if str(p, "type") != "fixed" {
		return nil
	}
	return hvlib.ReserveOn(str(p, "path"), n<<20)
}

// checkSourceTarget: copy and convert read a disk and write a new one at another path.
func checkSourceTarget(p map[string]any) error {
	if !isDisk(str(p, "path")) {
		return apperr.Invalid("params.path", "The disk to read ends in .vhdx or .vhd.")
	}
	if !isDisk(str(p, "target")) {
		return apperr.Invalid("params.target", "The new disk ends in .vhdx or .vhd.")
	}
	if strings.EqualFold(str(p, "path"), str(p, "target")) {
		return apperr.Invalid("params.target", "Choose a different name for the new disk.")
	}
	return nil
}

// reserveTarget: copy and convert write up to sizeMiB (the console's reading of the source's file size, or of the target's worst case) to the target's volume.
func reserveTarget(p map[string]any) []winmod.Reservation {
	n, _ := p["sizeMiB"].(int64)
	return hvlib.ReserveOn(str(p, "target"), n<<20)
}
