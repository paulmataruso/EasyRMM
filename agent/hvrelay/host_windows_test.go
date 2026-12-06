//go:build windows

package hvrelay

import (
	"context"
	"testing"
	"time"
	"unsafe"
)

// The row layout is the system's: MIB_IPNET_ROW2 is 88 bytes with the interface index at 28 and the state at 76.
func TestRowLayout(t *testing.T) {
	var r mibIPNetRow2
	if unsafe.Sizeof(r) != 88 || unsafe.Offsetof(r.IfIndex) != 28 || unsafe.Offsetof(r.MAC) != 40 || unsafe.Offsetof(r.MACLen) != 72 || unsafe.Offsetof(r.State) != 76 {
		t.Fatalf("size %d, index %d, mac %d, len %d, state %d", unsafe.Sizeof(r), unsafe.Offsetof(r.IfIndex), unsafe.Offsetof(r.MAC), unsafe.Offsetof(r.MACLen), unsafe.Offsetof(r.State))
	}
}

// The neighbour table reads on any Windows computer, in one system call, and every row is an address with a known state.
func TestWindowsNeighbors(t *testing.T) {
	ns, err := NewWindowsHost().Neighbors(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	for _, n := range ns {
		if !n.Addr.IsValid() || n.State < 0 || n.State > 6 || n.IfIndex <= 0 {
			t.Fatalf("%+v", n)
		}
	}
}

// A VM that is not on this computer (and a computer that has no Hyper-V at all) gives no VM, or an error: never a panic, never
// a VM that is not there. The read is bounded.
func TestWindowsSnapshotOfNoVM(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	defer cancel()
	snap, err := NewWindowsHost().Snapshot(ctx, "00000000-0000-4000-8000-000000000001")
	if err == nil && snap.VM != nil {
		t.Fatalf("found a VM that cannot exist: %+v", snap.VM)
	}
	if _, err := NewWindowsHost().Snapshot(ctx, "not a guid"); err == nil {
		t.Fatal("a bad ID was accepted")
	}
	// The script is one fixed text, encoded for -EncodedCommand: the encoding is reversible and holds nothing of the caller's.
	if len(encodedScript()) < len(hostScript) {
		t.Fatal("encodedScript")
	}
}
