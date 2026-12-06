//go:build windows

package main

import (
	"encoding/csv"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"

	"golang.org/x/sys/windows/registry"
)

const hyperVKey = `SOFTWARE\EasyRMM\HyperV`

type windowsHyperV struct{}

func platformHyperVHost() hyperVHost { return windowsHyperV{} }

func openHyperV(path string, access uint32) (registry.Key, error) {
	return registry.OpenKey(registry.LOCAL_MACHINE, path, access|registry.WOW64_64KEY)
}

// OpenOperations counts the journal entries that are not ended.
func (windowsHyperV) OpenOperations() (int, error) {
	ops, err := openHyperV(hyperVKey+`\Ops`, registry.READ)
	if errors.Is(err, registry.ErrNotExist) {
		return 0, nil
	}
	if err != nil {
		return 0, err
	}
	defer ops.Close()
	names, err := ops.ReadSubKeyNames(-1)
	if err != nil {
		return 0, err
	}
	open := 0
	for _, n := range names {
		k, err := openHyperV(hyperVKey+`\Ops\`+n, registry.READ)
		if err != nil {
			return 0, err
		}
		text, _, err := k.GetStringValue("entry")
		k.Close()
		if err != nil {
			return 0, err
		}
		var e struct {
			State string `json:"state"`
		}
		if json.Unmarshal([]byte(text), &e) != nil {
			return 0, errors.New("an operation record cannot be read")
		}
		switch e.State {
		case "starting", "running", "interrupted":
			open++
		}
	}
	return open, nil
}

// Remove deletes every task named "EasyRMM Hyper-V ..." (the runner, its work tasks and the revert tasks), the runner's folder and the
// journal key.
func (windowsHyperV) Remove() error {
	out, err := exec.Command(filepath.Join(os.Getenv("SystemRoot"), `System32\schtasks.exe`), "/Query", "/FO", "CSV", "/NH").Output() //nolint:gosec // fixed system binary
	if err == nil {
		rows, _ := csv.NewReader(strings.NewReader(string(out))).ReadAll()
		for _, r := range rows {
			if len(r) == 0 {
				continue
			}
			name := strings.TrimPrefix(r[0], `\`)
			if strings.HasPrefix(name, "EasyRMM Hyper-V ") {
				c := exec.Command(filepath.Join(os.Getenv("SystemRoot"), `System32\schtasks.exe`), "/Delete", "/TN", r[0], "/F") //nolint:gosec // fixed system binary
				c.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
				_ = c.Run()
			}
		}
	}
	_ = os.RemoveAll(filepath.Join(os.Getenv("ProgramFiles"), "EasyRMM", "HyperV"))
	return deleteKeyTree(hyperVKey)
}

// deleteKeyTree deletes a key and everything under it (the registry package deletes one key at a time).
func deleteKeyTree(path string) error {
	k, err := openHyperV(path, registry.READ)
	if errors.Is(err, registry.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	names, err := k.ReadSubKeyNames(-1)
	k.Close()
	if err != nil {
		return err
	}
	for _, n := range names {
		if err := deleteKeyTree(path + `\` + n); err != nil {
			return err
		}
	}
	err = registry.DeleteKey(registry.LOCAL_MACHINE, path)
	if err != nil && !errors.Is(err, registry.ErrNotExist) {
		return err
	}
	return nil
}
