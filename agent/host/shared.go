package host

import (
	"path/filepath"
	"slices"
)

// sharedSystemFolders are folders other programs share on a Linux or macOS
// machine. The agent never changes the mode of one (ADR-0084 amendment).
var sharedSystemFolders = []string{
	"/", "/bin", "/sbin", "/usr/bin", "/usr/sbin", "/usr/local/bin", "/usr/local/sbin", "/opt",
}

// IsSharedSystemFolder reports whether dir is one of the folders every
// program on the machine shares, which the agent does not own alone.
func IsSharedSystemFolder(dir string) bool {
	if dir == "" {
		return false
	}
	return slices.Contains(sharedSystemFolders, filepath.ToSlash(filepath.Clean(dir)))
}
