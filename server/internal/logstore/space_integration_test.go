//go:build integration

package logstore_test

import (
	"context"
	"errors"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/logstore"
)

// fakeSpace is a logs disk the test sets.
type fakeSpace struct {
	space   logstore.Space
	err     error
	reserve int64
	max     int64
	share   map[uuid.UUID]float64
	ballast bool
}

func (f *fakeSpace) Space() (logstore.Space, error)         { return f.space, f.err }
func (f *fakeSpace) Reserve(context.Context) (int64, error) { return f.reserve, nil }
func (f *fakeSpace) MaxSize(context.Context) (int64, error) { return f.max, nil }
func (f *fakeSpace) Ballast() (present, known bool)         { return f.ballast, true }
func (f *fakeSpace) Share(_ context.Context, o uuid.UUID) (float64, error) {
	if s, ok := f.share[o]; ok {
		return s, nil
	}
	return 1, nil
}

const gib = 1 << 30

func TestIngestStopsBeforeTheDiskFillsAndRefusesTheBiggestOrganizationFirst(t *testing.T) {
	f := newFx(t)
	disk := &fakeSpace{space: logstore.Space{Total: 1000 * gib, Free: 500 * gib}, ballast: true}
	// Something stored before the store watches its room, so that the sizes it first reads are not empty.
	if _, err := f.store.Ingest(f.ctx, f.device1(), batch(1, sealed(t, "linux.journal", ev(0, "first")))); err != nil {
		t.Fatal(err)
	}
	f.store.SetSpace(disk)
	other := logstore.Device{ID: f.device(f.glob, f.plt, "gx1"), Organization: f.glob, Site: f.plt}
	seq := int64(1)
	send := func(d logstore.Device) error {
		seq++
		_, err := f.store.Ingest(f.ctx, d, batch(seq, sealed(t, "linux.journal", ev(0, "one"))))
		return err
	}

	// Room: taken, and the state says so.
	if err := send(f.device1()); err != nil {
		t.Fatal(err)
	}
	st := f.store.State(f.ctx)
	if !st.Measured || st.Stopped || st.FloorBytes != 50*gib || st.Ballast != "present" || st.SharePastStart {
		t.Fatalf("%+v", st)
	}

	// The free-disk floor is 10 GiB or 5% of the disk, the larger, and stops ingest for everyone.
	disk.space.Free = 49 * gib
	if err := send(f.device1()); !errors.Is(err, logstore.ErrFull) {
		t.Fatalf("below the floor: %v", err)
	}
	if err := send(other); !errors.Is(err, logstore.ErrFull) {
		t.Fatalf("below the floor, another organization: %v", err)
	}
	if got := f.store.Stopped(f.ctx); got == "" {
		t.Fatal("not stopped")
	}
	// What others sharing the disk need is kept too.
	disk.space.Free, disk.reserve = 60*gib, 20*gib
	if err := send(f.device1()); !errors.Is(err, logstore.ErrFull) {
		t.Fatalf("the reserve for others: %v", err)
	}
	disk.reserve = 0
	if err := send(f.device1()); err != nil {
		t.Fatalf("back above the floor: %v", err)
	}
	// A small disk keeps 10 GiB.
	disk.space = logstore.Space{Total: 100 * gib, Free: 9 * gib}
	if st := f.store.State(f.ctx); !st.Stopped || st.FloorBytes != 10*gib {
		t.Fatalf("%+v", st)
	}

	// The size cap stops it for everyone too, and none is the default.
	disk.space = logstore.Space{Total: 1000 * gib, Free: 500 * gib}
	disk.max = 1
	if err := send(f.device1()); !errors.Is(err, logstore.ErrFull) {
		t.Fatalf("past the size cap: %v", err)
	}
	disk.max = 0

	// Past 90% of the usable space, an organization over its share is refused first and the others are not.
	disk.space = logstore.Space{Total: 10*gib + 1<<20, Free: 10*gib + 1<<20}
	disk.share = map[uuid.UUID]float64{f.acme: 0.0000001}
	if st := f.store.State(f.ctx); st.Stopped || !st.SharePastStart {
		t.Fatalf("%+v", st)
	}
	if err := send(f.device1()); !errors.Is(err, logstore.ErrFull) {
		t.Fatalf("over its share: %v", err)
	}
	if err := send(other); err != nil {
		t.Fatalf("an organization within its share: %v", err)
	}

	// A disk that cannot be read refuses nothing; the store is then not measured.
	disk.err = errors.New("no such directory")
	disk.share = nil
	if err := send(f.device1()); err != nil {
		t.Fatalf("an unreadable disk: %v", err)
	}
	if st := f.store.State(f.ctx); st.Measured {
		t.Fatalf("%+v", st)
	}
}
