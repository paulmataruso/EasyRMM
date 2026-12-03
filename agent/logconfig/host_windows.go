//go:build windows

package logconfig

import "golang.org/x/sys/windows"

// systemFreeBytes is the free space of the system volume.
func systemFreeBytes() (uint64, bool) {
	p, err := windows.UTF16PtrFromString(`C:\`)
	if err != nil {
		return 0, false
	}
	var free, total, totalFree uint64
	if err := windows.GetDiskFreeSpaceEx(p, &free, &total, &totalFree); err != nil {
		return 0, false
	}
	return free, true
}
