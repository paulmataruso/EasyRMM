package logstore

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestTheFloorIsTenGiBOrFivePercentAndWhatOthersNeed(t *testing.T) {
	if got := floor(Space{Total: 100 << 30}, 0); got != 10<<30 {
		t.Fatalf("a small disk keeps %d", got)
	}
	if got := floor(Space{Total: 1000 << 30}, 0); got != 50<<30 {
		t.Fatalf("a large disk keeps %d", got)
	}
	if got := floor(Space{Total: 1000 << 30}, 7<<30); got != 57<<30 {
		t.Fatalf("with the reserve %d", got)
	}
}

func TestDiskSpaceReadsTheFilesystemAndTheBallast(t *testing.T) {
	dir := t.TempDir()
	d := DiskSpace{Dir: dir}
	sp, err := d.Read()
	if err != nil || sp.Total == 0 || sp.Free > sp.Total {
		t.Fatalf("%+v %v", sp, err)
	}
	if present, known := d.Ballast(); present || !known {
		t.Fatalf("no ballast yet: present %v known %v", present, known)
	}
	f, err := os.Create(filepath.Join(dir, BallastName))
	if err != nil {
		t.Fatal(err)
	}
	if err := f.Truncate(BallastBytes); err != nil {
		t.Fatal(err)
	}
	_ = f.Close()
	if present, known := d.Ballast(); !present || !known {
		t.Fatalf("a ballast: present %v known %v", present, known)
	}
	// A truncated ballast does not count.
	if err := os.Truncate(filepath.Join(dir, BallastName), 1<<20); err != nil {
		t.Fatal(err)
	}
	if present, _ := d.Ballast(); present {
		t.Fatal("a ballast of 1 MiB")
	}
	// Where the logs root is not visible, nothing is known.
	if _, known := (DiskSpace{Dir: filepath.Join(dir, "missing")}).Ballast(); known {
		t.Fatal("a missing directory is known")
	}
	if _, err := (DiskSpace{Dir: dir, Stat: func(string) (Space, error) { return Space{}, errors.New("x") }}).Read(); err == nil {
		t.Fatal("a failing read")
	}
	// A store with no source of room measures nothing and refuses nothing.
	s := &Store{}
	if st := s.State(t.Context()); st.Measured || st.Ballast != "unknown" || s.Stopped(t.Context()) != "" || s.admit(t.Context(), [16]byte{}) != nil {
		t.Fatalf("%+v", st)
	}
}
