package winevent

import (
	"errors"
	"reflect"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/eventrules"
)

func TestChannelListCarriesFreeSpace(t *testing.T) {
	be := newBackend()
	be.free = 5 << 30
	o := exec(t, be, eventrules.Input{Op: eventrules.OpChannels}, Options{})
	if o.res.Crash == nil || o.res.Crash.Free == nil || *o.res.Crash.Free != 5<<30 {
		t.Fatalf("%+v", o.res.Crash)
	}
	be.freeErr = errors.New("no volume")
	o = exec(t, be, eventrules.Input{Op: eventrules.OpChannels}, Options{})
	if o.res.Crash == nil || o.res.Crash.Free != nil {
		t.Fatalf("%+v", o.res.Crash)
	}
}

func TestPolicyNames(t *testing.T) {
	set := map[string]bool{"MaxSize": true, "AutoBackupLogFiles": true, "Other": true}
	got := policyNames(func(v string) bool { return set[v] })
	if want := []string{"maxSize", "autoBackup"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
	if got := policyNames(func(string) bool { return false }); got != nil {
		t.Fatalf("no values set: got %v", got)
	}
}
