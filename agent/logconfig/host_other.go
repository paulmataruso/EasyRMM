//go:build !windows

package logconfig

func systemFreeBytes() (uint64, bool) { return 0, false }
