package quickassist

import (
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

// BaseFor is where a session's folder goes: under ProgramData when the
// runner is elevated, under the user's own local data otherwise (ADR-0080).
func BaseFor(elevated bool) string {
	root := os.Getenv("ProgramData")
	if !elevated || root == "" {
		if l := os.Getenv("LOCALAPPDATA"); l != "" {
			root = l
		}
	}
	if root == "" {
		root = os.TempDir()
	}
	return filepath.Join(root, "EasyRMM", "QuickAssist")
}

// Relaunch starts this program again with administrator rights through UAC
// and reports whether it did; the caller then exits. A user who declines
// UAC gets false and continues without elevation (screen and inventory only).
func Relaunch(self string, args []string) bool {
	verb, _ := syscall.UTF16PtrFromString("runas")
	exe, _ := syscall.UTF16PtrFromString(self)
	params, _ := syscall.UTF16PtrFromString(strings.Join(quoteAll(args), " "))
	return windows.ShellExecute(0, verb, exe, params, nil, windows.SW_NORMAL) == nil
}

func quoteAll(a []string) []string {
	out := make([]string, len(a))
	for i, s := range a {
		out[i] = syscall.EscapeArg(s)
	}
	return out
}

// removeNodeKeys deletes the registry keys MeshAgent made for this
// session's service name, by that exact name only: never "Mesh Agent" or any
// other (ADR-0071).
func removeNodeKeys(name string) []string {
	var left []string
	for _, root := range []registry.Key{registry.LOCAL_MACHINE, registry.CURRENT_USER} {
		for _, view := range []uint32{registry.WOW64_64KEY, registry.WOW64_32KEY} {
			path := `SOFTWARE\Open Source\` + name
			k, err := registry.OpenKey(root, path, registry.READ|view)
			if err != nil {
				continue
			}
			_ = k.Close()
			if err := registry.DeleteKey(root, path); err != nil {
				left = append(left, path)
			}
		}
	}
	return left
}
