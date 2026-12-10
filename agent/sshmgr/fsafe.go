//go:build linux

package sshmgr

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"
)

// Safe file access for files a user owns (ADR-0102, authorized_keys).
//
// The agent runs as root and writes into a home directory that a less
// privileged user controls. So every component of the path is opened through
// a descriptor with O_NOFOLLOW (a symlink at any level is refused), owners and
// modes are read from the descriptor (never from a path that could change),
// and the file is replaced by a rename inside a directory held open.

// MaxKeysFileBytes bounds an authorized_keys file the agent reads or writes.
const MaxKeysFileBytes = 1 << 20

// FileID names the state of a file as read, so that a write can tell that
// somebody else changed it meanwhile.
type FileID struct {
	Exists  bool
	Dev     uint64
	Ino     uint64
	Size    int64
	MtimeNs int64
	SHA256  string
}

// SafeDir is a directory held open, already checked.
type SafeDir struct {
	fd int
}

// Close releases the descriptor.
func (d *SafeDir) Close() {
	if d != nil && d.fd >= 0 {
		_ = unix.Close(d.fd)
		d.fd = -1
	}
}

// testHook runs between a file's read and the final check of a write; tests
// use it to change the file at that moment.
var testHook func()

func asRefusal(err error, what string) error {
	switch {
	case err == nil:
		return nil
	case errors.Is(err, unix.ELOOP), errors.Is(err, unix.ENOTDIR):
		return Fail("symlink_refused", what+" is a symbolic link or not a folder.")
	case errors.Is(err, unix.ENOENT):
		return Fail("not_found", what+" does not exist.")
	case errors.Is(err, unix.EACCES), errors.Is(err, unix.EPERM):
		return Fail("unsafe_permissions", "The agent may not open "+what+".")
	}
	return Fail("io_error", "Could not open "+what+".")
}

// modeOK: nobody but the owner may write to a folder above the home folder. A
// sticky folder (like /tmp) only lets an owner remove an entry, so it passes.
func modeOK(st *unix.Stat_t) bool {
	return st.Mode&unix.S_ISVTX != 0 || st.Mode&0o022 == 0
}

func openStep(fd int, name string) (int, error) {
	return unix.Openat(fd, name, unix.O_PATH|unix.O_NOFOLLOW|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
}

// OpenHome opens the user's home directory safely. The folders above it must
// belong to root (or the agent's user) and be writable by nobody else; home
// and everything below must belong to uid or root and be writable by nobody
// else; no component is a symbolic link, but a link in the system part of
// the path (for example /home -> /var/home) is followed once, up front, and
// the target is checked like any other.
func OpenHome(home string, uid int) (*SafeDir, error) {
	if !filepath.IsAbs(home) || filepath.Clean(home) != home || home == "/" {
		return nil, Fail("unsafe_permissions", "The home folder is not a plain absolute path.")
	}
	euid := os.Geteuid()
	parent, err := filepath.EvalSymlinks(filepath.Dir(home))
	if err != nil {
		return nil, asRefusal(unix.ENOENT, "The home folder")
	}
	root, err := unix.Open("/", unix.O_PATH|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, Fail("io_error", "Could not open the root folder.")
	}
	fd := root
	closeOnErr := func() { _ = unix.Close(fd) }
	comps := []string{}
	for _, c := range strings.Split(strings.Trim(parent, "/"), "/") {
		if c != "" {
			comps = append(comps, c)
		}
	}
	for _, c := range comps {
		next, err := openStep(fd, c)
		if err != nil {
			closeOnErr()
			return nil, asRefusal(err, "A folder above the home folder")
		}
		_ = unix.Close(fd)
		fd = next
		var st unix.Stat_t
		if err := unix.Fstat(fd, &st); err != nil {
			closeOnErr()
			return nil, Fail("io_error", "Could not read a folder above the home folder.")
		}
		if (int(st.Uid) != 0 && int(st.Uid) != euid) || !modeOK(&st) {
			closeOnErr()
			return nil, Fail("unsafe_permissions", "A folder above the home folder is not safe: "+c)
		}
	}
	next, err := openStep(fd, filepath.Base(home))
	_ = unix.Close(fd)
	if err != nil {
		return nil, asRefusal(err, "The home folder")
	}
	d := &SafeDir{fd: next}
	if err := d.check(uid, "The home folder"); err != nil {
		d.Close()
		return nil, err
	}
	return d, nil
}

func (d *SafeDir) check(uid int, what string) error {
	var st unix.Stat_t
	if err := unix.Fstat(d.fd, &st); err != nil {
		return Fail("io_error", "Could not read "+what+".")
	}
	if (int(st.Uid) != uid && int(st.Uid) != 0) || st.Mode&0o022 != 0 {
		return Fail("unsafe_permissions", what+" is not owned by the user or can be written by others.")
	}
	return nil
}

// Sub opens a folder inside d, creating it (0700, owned by uid:gid) when
// create is set and it is missing.
func (d *SafeDir) Sub(name string, uid, gid int, create bool) (*SafeDir, error) {
	fd, err := openStep(d.fd, name)
	if errors.Is(err, unix.ENOENT) && create {
		if err := unix.Mkdirat(d.fd, name, 0o700); err != nil && !errors.Is(err, unix.EEXIST) {
			return nil, Fail("io_error", "Could not create the folder.")
		}
		fd, err = openStep(d.fd, name)
		if err == nil {
			if err := unix.Fchownat(d.fd, name, uid, gid, unix.AT_SYMLINK_NOFOLLOW); err != nil {
				_ = unix.Close(fd)
				return nil, Fail("io_error", "Could not give the folder to its user.")
			}
		}
	}
	if err != nil {
		return nil, asRefusal(err, "The folder")
	}
	sub := &SafeDir{fd: fd}
	if err := sub.check(uid, "The folder"); err != nil {
		sub.Close()
		return nil, err
	}
	return sub, nil
}

func idOf(st *unix.Stat_t, data []byte) FileID {
	sum := sha256.Sum256(data)
	return FileID{Exists: true, Dev: st.Dev, Ino: st.Ino, Size: st.Size, MtimeNs: st.Mtim.Nano(), SHA256: hex.EncodeToString(sum[:])}
}

// ReadFile reads a regular file of the folder. A file that is not there gives
// nil data and an ID with Exists false. A symbolic link, a file with more than
// one hard link, one that belongs to somebody else or is writable by others is
// refused.
func (d *SafeDir) ReadFile(name string, uid int) ([]byte, FileID, error) {
	fd, err := unix.Openat(d.fd, name, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if errors.Is(err, unix.ENOENT) {
		return nil, FileID{}, nil
	}
	if err != nil {
		return nil, FileID{}, asRefusal(err, "The file")
	}
	f := os.NewFile(uintptr(fd), name)
	defer f.Close()
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return nil, FileID{}, Fail("io_error", "Could not read the file.")
	}
	if st.Mode&unix.S_IFMT != unix.S_IFREG {
		return nil, FileID{}, Fail("symlink_refused", "The file is not a regular file.")
	}
	if st.Nlink > 1 {
		return nil, FileID{}, Fail("hard_linked", "The file has more than one hard link.")
	}
	if (int(st.Uid) != uid && int(st.Uid) != 0) || st.Mode&0o022 != 0 {
		return nil, FileID{}, Fail("unsafe_permissions", "The file is not owned by the user or can be written by others.")
	}
	data, err := io.ReadAll(io.LimitReader(f, MaxKeysFileBytes+1))
	if err != nil {
		return nil, FileID{}, Fail("io_error", "Could not read the file.")
	}
	if len(data) > MaxKeysFileBytes {
		return nil, FileID{}, Fail("too_large", "The file is too large.")
	}
	return data, idOf(&st, data), nil
}

// WriteFile replaces the file with data (mode 0600, owned by uid:gid) through
// a temporary file and a rename. before is the FileID the caller's read gave:
// if the file is no longer that file, nothing is replaced (changed_meanwhile).
func (d *SafeDir) WriteFile(name string, data []byte, uid, gid int, before FileID) error {
	if len(data) > MaxKeysFileBytes {
		return Fail("too_large", "The file would be too large.")
	}
	var rnd [6]byte
	if _, err := rand.Read(rnd[:]); err != nil {
		return Fail("io_error", "No random bytes.")
	}
	tmp := "." + name + ".easyrmm-" + hex.EncodeToString(rnd[:])
	fd, err := unix.Openat(d.fd, tmp, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0o600)
	if err != nil {
		return Fail("io_error", "Could not create a temporary file.")
	}
	f := os.NewFile(uintptr(fd), tmp)
	done := false
	defer func() {
		_ = f.Close()
		if !done {
			_ = unix.Unlinkat(d.fd, tmp, 0)
		}
	}()
	if err := unix.Fchown(fd, uid, gid); err != nil {
		return Fail("io_error", "Could not give the file to its user.")
	}
	if err := unix.Fchmod(fd, 0o600); err != nil {
		return Fail("io_error", "Could not set the file's mode.")
	}
	if _, err := f.Write(data); err != nil {
		return Fail("io_error", "Could not write the file.")
	}
	if err := f.Sync(); err != nil {
		return Fail("io_error", "Could not save the file.")
	}
	if testHook != nil {
		testHook()
	}
	if err := d.sameAs(name, before); err != nil {
		return err
	}
	if err := unix.Renameat(d.fd, tmp, d.fd, name); err != nil {
		return Fail("io_error", "Could not put the file in place.")
	}
	done = true
	if dfd, err := unix.Openat(d.fd, ".", unix.O_RDONLY|unix.O_DIRECTORY|unix.O_CLOEXEC, 0); err == nil {
		_ = unix.Fsync(dfd)
		_ = unix.Close(dfd)
	}
	return nil
}

// Has reports whether an entry of the folder exists (a symbolic link counts;
// it is not followed).
func (d *SafeDir) Has(name string) bool {
	var st unix.Stat_t
	return unix.Fstatat(d.fd, name, &st, unix.AT_SYMLINK_NOFOLLOW) == nil
}

// sameAs checks that the file is still the one before describes.
func (d *SafeDir) sameAs(name string, before FileID) error {
	var st unix.Stat_t
	err := unix.Fstatat(d.fd, name, &st, unix.AT_SYMLINK_NOFOLLOW)
	if errors.Is(err, unix.ENOENT) {
		if before.Exists {
			return Fail("changed_meanwhile", "The file changed while it was being written.")
		}
		return nil
	}
	if err != nil {
		return Fail("io_error", "Could not read the file.")
	}
	if !before.Exists || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Nlink > 1 ||
		st.Dev != before.Dev || st.Ino != before.Ino || st.Size != before.Size || st.Mtim.Nano() != before.MtimeNs {
		return Fail("changed_meanwhile", "The file changed while it was being written.")
	}
	return nil
}
