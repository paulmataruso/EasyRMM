//go:build windows

package logcollect

import (
	"os"

	"golang.org/x/sys/windows"
)

// inodeSize is the file's identity (its volume and index, which stay the same
// when it is renamed, as a rotated log is) and its size.
func inodeSize(f *os.File) (uint64, int64, error) {
	var info windows.ByHandleFileInformation
	if err := windows.GetFileInformationByHandle(windows.Handle(f.Fd()), &info); err != nil {
		return 0, 0, err
	}
	id := uint64(info.FileIndexHigh)<<32 | uint64(info.FileIndexLow)
	id ^= uint64(info.VolumeSerialNumber) << 48
	return id, int64(info.FileSizeHigh)<<32 | int64(info.FileSizeLow), nil
}
