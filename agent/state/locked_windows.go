//go:build windows

package state

import (
	"errors"
	"syscall"
)

// errSharingViolation is ERROR_SHARING_VIOLATION: another program, an antivirus
// scan for one, has the file open.
const errSharingViolation syscall.Errno = 32

// sharingViolation tells whether err is a sharing violation.
func sharingViolation(err error) bool {
	var en syscall.Errno
	return errors.As(err, &en) && en == errSharingViolation
}
