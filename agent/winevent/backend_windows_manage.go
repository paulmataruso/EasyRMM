//go:build windows

package winevent

import (
	"fmt"
	"os"
	"path/filepath"
	"unsafe"

	"golang.org/x/sys/windows"

	"github.com/paulmataruso/easyrmm/internal/eventrules"
)

// The operations that change a channel (ADR-0068, slices 4 and 6):
// EvtSetChannelConfigProperty and EvtSaveChannelConfig, and EvtClearLog with a
// backup path.

func (b *winBackend) GetConfig(name string) (ChannelConfig, error) {
	cfg, err := b.channelConfig(name)
	if err != nil {
		return ChannelConfig{}, err
	}
	defer closeHandle(cfg)
	c := ChannelConfig{Type: "admin"}
	v, _, err := cfgProp(cfg, cfgType)
	if err != nil {
		return c, mapErr(err)
	}
	if int(uint32(v.Value)) < len(channelTypes) { //nolint:gosec // an enum
		c.Type = channelTypes[uint32(v.Value)] //nolint:gosec // an enum, checked above
	}
	boolOf := func(id uint32) (bool, error) {
		v, _, err := cfgProp(cfg, id)
		if err != nil {
			return false, mapErr(err)
		}
		return v.Type == varBoolean && uint32(v.Value) != 0, nil //nolint:gosec // a BOOL
	}
	if c.Enabled, err = boolOf(cfgEnabled); err != nil {
		return c, err
	}
	if c.Retention, err = boolOf(cfgRetention); err != nil {
		return c, err
	}
	if c.AutoBackup, err = boolOf(cfgAutoBackup); err != nil {
		return c, err
	}
	sz, _, err := cfgProp(cfg, cfgMaxSize)
	if err != nil {
		return c, mapErr(err)
	}
	if sz.Type == varUInt64 {
		c.MaxSize = int64(sz.Value) //nolint:gosec // a size
	}
	return c, nil
}

func setCfgProp(cfg windows.Handle, id, typ uint32, value uint64) error {
	v := evtVariant{Value: value, Type: typ}
	_, err := call(procEvtSetChannelConfigProperty, uintptr(cfg), uintptr(id), 0, uintptr(unsafe.Pointer(&v))) //nolint:gosec // an EVT_VARIANT
	return mapErr(err)
}

func boolWord(b bool) uint64 {
	if b {
		return 1
	}
	return 0
}

// SetConfig sets what differs from the current settings, then saves them once.
func (b *winBackend) SetConfig(name string, c ChannelConfig) error {
	cur, err := b.GetConfig(name)
	if err != nil {
		return err
	}
	cfg, err := b.channelConfig(name)
	if err != nil {
		return err
	}
	defer closeHandle(cfg)
	if c.MaxSize != cur.MaxSize {
		if err := setCfgProp(cfg, cfgMaxSize, varUInt64, uint64(c.MaxSize)); err != nil { //nolint:gosec // bounded by the input's check
			return fmt.Errorf("setting the size: %w", err)
		}
	}
	// Retention goes first when it is turned on and last when it is turned
	// off, so that auto-backup is never set without it.
	setRet := func() error {
		if c.Retention != cur.Retention {
			return setCfgProp(cfg, cfgRetention, varBoolean, boolWord(c.Retention))
		}
		return nil
	}
	setAuto := func() error {
		if c.AutoBackup != cur.AutoBackup {
			return setCfgProp(cfg, cfgAutoBackup, varBoolean, boolWord(c.AutoBackup))
		}
		return nil
	}
	first, second := setRet, setAuto
	if !c.Retention {
		first, second = setAuto, setRet
	}
	if err := first(); err != nil {
		return fmt.Errorf("setting retention: %w", err)
	}
	if err := second(); err != nil {
		return fmt.Errorf("setting retention: %w", err)
	}
	if c.Enabled != cur.Enabled {
		if err := setCfgProp(cfg, cfgEnabled, varBoolean, boolWord(c.Enabled)); err != nil {
			return fmt.Errorf("enabling or disabling: %w", err)
		}
	}
	if _, err := call(procEvtSaveChannelConfig, uintptr(cfg), 0); err != nil {
		return fmt.Errorf("saving: %w", mapErr(err))
	}
	return nil
}

func (b *winBackend) Stats(name string) (int64, int64, error) {
	log, err := b.openLog(name)
	if err != nil {
		return 0, 0, err
	}
	defer closeHandle(log)
	var count, size int64
	if v, _, err := logProp(log, logCount); err == nil && v.Type == varUInt64 {
		count = int64(v.Value) //nolint:gosec // a count
	}
	v, _, err := logProp(log, logSize)
	if err != nil {
		return count, 0, mapErr(err)
	}
	if v.Type == varUInt64 {
		size = int64(v.Value) //nolint:gosec // a size
	}
	return count, size, nil
}

// logsDir is where the computer's own logs and their archives are.
func logsDir() string {
	root := os.Getenv("SystemRoot")
	if root == "" {
		root = `C:\Windows`
	}
	return filepath.Join(root, "System32", "winevt", "Logs")
}

// backupSDDL is the access list of the backup folder, not inherited: SYSTEM
// and Administrators, and the Event Log service, with full control.
const backupSDDL = "D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FA;;;S-1-5-80-880578595-1860270145-482643319-2788375705-1540778122)"

func (b *winBackend) BackupDir() (string, error) {
	dir := filepath.Join(logsDir(), eventrules.BackupFolder)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	sd, err := windows.SecurityDescriptorFromString(backupSDDL)
	if err != nil {
		return "", err
	}
	dacl, _, err := sd.DACL()
	if err != nil {
		return "", err
	}
	err = windows.SetNamedSecurityInfo(dir, windows.SE_FILE_OBJECT,
		windows.DACL_SECURITY_INFORMATION|windows.PROTECTED_DACL_SECURITY_INFORMATION, nil, nil, dacl, nil)
	if err != nil {
		return "", fmt.Errorf("setting the folder's access list: %w", err)
	}
	return dir, nil
}

func (b *winBackend) FreeBytes() (uint64, error) {
	p, err := windows.UTF16PtrFromString(logsDir())
	if err != nil {
		return 0, err
	}
	var free, total, totalFree uint64
	if err := windows.GetDiskFreeSpaceEx(p, &free, &total, &totalFree); err != nil {
		return 0, err
	}
	return free, nil
}

func (b *winBackend) ClearLog(name, backupPath string) error {
	p, err := u16(name)
	if err != nil {
		return err
	}
	t, err := u16(backupPath)
	if err != nil {
		return err
	}
	_, err = call(procEvtClearLog, 0, uintptr(unsafe.Pointer(p)), uintptr(unsafe.Pointer(t)), 0) //nolint:gosec // wide strings of this call
	return mapErr(err)
}
