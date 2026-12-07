package hyperv

import (
	"testing"
	"time"

	"github.com/google/uuid"
)

const vmA = "11111111-1111-4111-8111-111111111111"

func TestNormalizeMAC(t *testing.T) {
	for in, want := range map[string]string{"00-15-5d-01-02-03": "00155D010203", "00:15:5D:01:02:03": "00155D010203", "00155d010203": "00155D010203", "0015.5d01.0203": "00155D010203"} {
		if got, ok := NormalizeMAC(in); !ok || got != want {
			t.Errorf("%q: %q %v", in, got, ok)
		}
	}
	for _, in := range []string{"", "not-a-mac", "00:15:5D:01:02", "00:00:00:00:00:00", "00155D01020G", "00155D0102030405"} {
		if got, ok := NormalizeMAC(in); ok {
			t.Errorf("%q should not be a MAC: %q", in, got)
		}
	}
}

func TestNormalizeSerial(t *testing.T) {
	if got := NormalizeSerial("  1234-5678-9012  "); got != "1234-5678-9012" {
		t.Errorf("got %q", got)
	}
	for _, in := range []string{"", "None", "To Be Filled By O.E.M.", "Default string", "0", "0000-0000", "System Serial Number"} {
		if got := NormalizeSerial(in); got != "" {
			t.Errorf("%q is a placeholder, got %q", in, got)
		}
	}
}

func TestParseGuestVMs(t *testing.T) {
	inv := `{"total":4,"truncated":false,"vms":[
		{"id":"` + vmA + `","name":"web","state":"running","serial":"abc-1","guid":"G","macs":["00-15-5D-01-02-03","00155d010203"]},
		{"id":"NOT-A-GUID","name":"bad"},
		{"id":"22222222-2222-4222-8222-222222222222","name":"two"},
		{"id":"` + vmA + `","name":"dupe"}]}`
	vms, whole := ParseGuestVMs("hyperv.inventory", []byte(inv))
	if !whole || len(vms) != 2 {
		t.Fatalf("whole=%v vms=%+v", whole, vms)
	}
	if v := vms[0]; v.Serial != "ABC-1" || len(v.MACs) != 1 || v.MACs[0] != "00155D010203" || v.Name != "web" {
		t.Errorf("%+v", v)
	}
	if _, whole := ParseGuestVMs("hyperv.inventory", []byte(`{"truncated":true,"vms":[]}`)); whole {
		t.Error("a truncated inventory is not whole")
	}
	list, whole := ParseGuestVMs("hyperv.vm_list", []byte(`{"items":[{"id":"`+vmA+`","name":"web","biosSerial":"S1","macs":["00155D010203"]}],"next":null,"total":1}`))
	if whole || len(list) != 1 || list[0].Serial != "S1" {
		t.Errorf("vm_list: %v %+v", whole, list)
	}
	for _, a := range []string{"hyperv.status", "hyperv.switch_list"} {
		if v, w := ParseGuestVMs(a, []byte(inv)); v != nil || w {
			t.Errorf("%s is not a VM report", a)
		}
	}
	if v, w := ParseGuestVMs("hyperv.inventory", []byte(`{`)); v != nil || w {
		t.Error("unreadable")
	}
}

func TestResolve(t *testing.T) {
	host, org, site, g1, g2 := uuid.New(), uuid.New(), uuid.New(), uuid.New(), uuid.New()
	now := time.Now()
	vm := GuestVM{ID: vmA, Name: "web", Serial: "S1", MACs: []string{"00155D010203"}}
	ms := []Match{{Device: g1, Serial: "s1"}, {Device: g2, MACs: []string{"00:15:5d:01:02:03"}}, {Device: uuid.New(), Serial: "OTHER", MACs: []string{"AABBCCDDEEFF"}}, {Device: host, Serial: "S1"}}

	r := resolve(nil, host, org, site, vm, ms, nil, now)
	if r.State != LinkProposed || len(r.Candidates) != 2 || r.Guest != nil {
		t.Fatalf("a match is proposed, never linked: %+v", r)
	}
	if ev := r.Evidence[g1.String()]; len(ev) != 1 || ev[0] != "serial" {
		t.Errorf("evidence %v", ev)
	}
	if ev := r.Evidence[g2.String()]; len(ev) != 1 || ev[0] != "mac" {
		t.Errorf("evidence %v", ev)
	}
	if none := resolve(nil, host, org, site, vm, nil, nil, now); none.State != LinkNone {
		t.Errorf("no match: %+v", none)
	}
	if blank := resolve(nil, host, org, site, GuestVM{ID: vmA}, []Match{{Device: g1}}, nil, now); blank.State != LinkNone {
		t.Errorf("a VM with nothing to match: %+v", blank)
	}

	// Not this device is kept; the other candidate remains; a refusal of all leaves "refused".
	old := r
	old.Refused = []uuid.UUID{g1}
	r2 := resolve(&old, host, org, site, vm, ms, nil, now)
	if r2.State != LinkProposed || len(r2.Candidates) != 1 || r2.Candidates[0] != g2 {
		t.Errorf("refused stays refused: %+v", r2)
	}
	old.Refused = []uuid.UUID{g1, g2}
	if r3 := resolve(&old, host, org, site, vm, ms, nil, now); r3.State != LinkRefused || len(r3.Candidates) != 0 {
		t.Errorf("all refused is not re-proposed: %+v", r3)
	}
	// A new matching computer is proposed again.
	g3 := uuid.New()
	if r4 := resolve(&old, host, org, site, vm, append(ms, Match{Device: g3, Serial: "S1"}), nil, now); r4.State != LinkProposed || len(r4.Candidates) != 1 || r4.Candidates[0] != g3 {
		t.Errorf("a new candidate: %+v", r4)
	}

	// A linked VM stays linked, whatever the report says; its computer is not offered to other VMs.
	linked := resolve(nil, host, org, site, vm, ms, nil, now)
	linked.State, linked.Guest, linked.Basis = LinkLinked, &g1, BasisOperator
	if r5 := resolve(&linked, host, org, site, GuestVM{ID: vmA, Name: "renamed"}, nil, nil, now); r5.State != LinkLinked || *r5.Guest != g1 || r5.VM.Name != "renamed" {
		t.Errorf("a link survives: %+v", r5)
	}
	if r6 := resolve(nil, host, org, site, vm, ms, map[uuid.UUID]bool{g1: true}, now); len(r6.Candidates) != 1 || r6.Candidates[0] != g2 {
		t.Errorf("a computer linked to another VM is not proposed: %+v", r6)
	}
	// The host moved to another organization: the link and the answers do not follow.
	if r7 := resolve(&linked, host, uuid.New(), site, vm, nil, nil, now); r7.State != LinkNone || r7.Guest != nil || len(r7.Refused) != 0 {
		t.Errorf("another organization: %+v", r7)
	}
	// The linked computer was deleted (the column became NULL): the VM is not linked any more.
	gone := linked
	gone.Guest = nil
	if r8 := resolve(&gone, host, org, site, vm, nil, nil, now); r8.State != LinkNone {
		t.Errorf("deleted computer: %+v", r8)
	}
}

func TestSeenRewrittenHourlyAtMost(t *testing.T) {
	host, org, site := uuid.New(), uuid.New(), uuid.New()
	t0 := time.Now()
	vm := GuestVM{ID: vmA, Name: "web"}
	first := resolve(nil, host, org, site, vm, nil, nil, t0)
	again := resolve(&first, host, org, site, vm, nil, nil, t0.Add(59*time.Minute))
	if !first.same(again) || !again.SeenAt.Equal(t0) {
		t.Errorf("within the hour nothing is written: %+v", again)
	}
	later := resolve(&first, host, org, site, vm, nil, nil, t0.Add(61*time.Minute))
	if first.same(later) || !later.SeenAt.Equal(t0.Add(61*time.Minute)) {
		t.Errorf("after the hour seen_at moves: %+v", later)
	}
	renamed := resolve(&first, host, org, site, GuestVM{ID: vmA, Name: "other"}, nil, nil, t0.Add(time.Minute))
	if first.same(renamed) {
		t.Error("a changed name is written")
	}
}
