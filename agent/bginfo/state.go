package bginfo

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode/utf16"
)

// Registry value types the snapshot keeps (the Windows numbers).
const (
	RegSZ       = 1
	RegExpandSZ = 2
	RegBinary   = 3
	RegDWord    = 4
	RegQWord    = 11
)

// The values of the user's desktop settings that make up what "the same
// wallpaper" means, under HKEY_USERS\<SID>. A key marked all is saved with
// every value it holds: the slideshow and Spotlight settings are many.
type trackedKey struct {
	Key   string
	Names []string // empty: every value
}

// Tracked lists what is saved and put back.
var Tracked = []trackedKey{
	{`Control Panel\Desktop`, []string{"Wallpaper", "WallpaperStyle", "TileWallpaper"}},
	{`Control Panel\Colors`, []string{"Background"}},
	{`Software\Microsoft\Windows\CurrentVersion\Explorer\Wallpapers`, nil},
	{`Software\Microsoft\Windows\CurrentVersion\DesktopSpotlight\Settings`, nil},
}

// Desktop key and value that name the wallpaper picture.
const (
	desktopKey    = `Control Panel\Desktop`
	wallpaperName = "Wallpaper"
)

// Value is one saved registry value, or the fact that it was not there.
type Value struct {
	Key     string `json:"key"`
	Name    string `json:"name"`
	Present bool   `json:"present"`
	Type    uint32 `json:"type,omitempty"`
	Data    []byte `json:"data,omitempty"`
}

// String is the value as text, for REG_SZ and REG_EXPAND_SZ.
func (v Value) String() string {
	if !v.Present || (v.Type != RegSZ && v.Type != RegExpandSZ) || len(v.Data) < 2 {
		return ""
	}
	u := make([]uint16, 0, len(v.Data)/2)
	for i := 0; i+1 < len(v.Data); i += 2 {
		u = append(u, uint16(v.Data[i])|uint16(v.Data[i+1])<<8)
	}
	return strings.TrimRight(string(utf16.Decode(u)), "\x00")
}

// SZ makes a REG_SZ value.
func SZ(key, name, s string) Value {
	u := utf16.Encode([]rune(s + "\x00"))
	b := make([]byte, 0, len(u)*2)
	for _, c := range u {
		b = append(b, byte(c&0xff), byte(c>>8)) //nolint:gosec // the two bytes of a UTF-16 unit
	}
	return Value{Key: key, Name: name, Present: true, Type: RegSZ, Data: b}
}

// wallpaperOf is the Wallpaper value in a snapshot, "" when absent.
func wallpaperOf(vals []Value) string {
	for _, v := range vals {
		if v.Key == desktopKey && v.Name == wallpaperName {
			return v.String()
		}
	}
	return ""
}

// Entry is what the agent saved of one user's desktop before it changed it.
type Entry struct {
	SID     string  `json:"sid"`
	Session uint32  `json:"session"`
	Values  []Value `json:"values"`
	// DisplayPath is what SPI_GETDESKWALLPAPER returned before: the picture
	// that was showing, which for a slideshow is its current picture.
	DisplayPath string `json:"displayPath"`
	// OurPath is the picture the agent drew; Backup the copy of Windows'
	// own rendering (TranscodedWallpaper) taken before, "" when none.
	OurPath string `json:"ourPath"`
	Backup  string `json:"backup,omitempty"`
	// Shown is what the agent last said it showed; a change in the
	// technician or the session count draws the picture again.
	Shown   string    `json:"shown"`
	Applied time.Time `json:"applied"`
	// Released says the user chose another wallpaper during the session:
	// the agent leaves it alone and only removes its own files.
	Released bool `json:"released,omitempty"`
}

// stateFile is the file on disk: one entry per user.
type stateFile struct {
	Version int      `json:"version"`
	Entries []*Entry `json:"entries"`
}

// loadState reads the state file; a missing file is no state.
func loadState(path string) (*stateFile, error) {
	b, err := os.ReadFile(path) //nolint:gosec // the agent's own state file
	if errors.Is(err, os.ErrNotExist) {
		return &stateFile{Version: 1}, nil
	}
	if err != nil {
		return nil, err
	}
	var s stateFile
	if err := json.Unmarshal(b, &s); err != nil {
		return nil, err
	}
	return &s, nil
}

// save writes the file whole and replaces the old one in a single rename;
// an empty state removes the file.
func (s *stateFile) save(path string) error {
	if len(s.Entries) == 0 {
		if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		return nil
	}
	s.Version = 1
	b, err := json.Marshal(s)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	tmp := path + ".tmp"
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600) //nolint:gosec // the agent's own state file
	if err != nil {
		return err
	}
	if _, err = f.Write(b); err == nil {
		err = f.Sync()
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return os.Rename(tmp, path)
}

// find is the entry of one user's session.
func (s *stateFile) find(sid string, session uint32) *Entry {
	for _, e := range s.Entries {
		if e.SID == sid && e.Session == session {
			return e
		}
	}
	return nil
}

// sibling is an entry of the same user in any session: it holds the settings
// saved before the agent changed anything.
func (s *stateFile) sibling(sid string) *Entry {
	for _, e := range s.Entries {
		if e.SID == sid {
			return e
		}
	}
	return nil
}

func (s *stateFile) drop(e *Entry) {
	for i, x := range s.Entries {
		if x == e {
			s.Entries = append(s.Entries[:i], s.Entries[i+1:]...)
			return
		}
	}
}
