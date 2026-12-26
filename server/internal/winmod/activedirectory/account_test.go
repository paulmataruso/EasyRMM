package activedirectory

import (
	"testing"

	"github.com/google/uuid"
)

// An account is tried on an online controller of its own domain, in the site asked for when there is one.
func TestPickTestController(t *testing.T) {
	hq, branch := uuid.New(), uuid.New()
	a, b, c := uuid.New(), uuid.New(), uuid.New()
	domains := []Domain{
		{Name: "other.test", Controllers: []Candidate{{DeviceID: a, SiteID: branch, Online: true}}},
		{Name: "corp.test", Chosen: &c, Controllers: []Candidate{
			{DeviceID: b, SiteID: branch, Online: true},
			{DeviceID: c, SiteID: hq, Online: true},
			{DeviceID: uuid.New(), SiteID: branch},
		}},
	}
	for _, x := range []struct {
		site *uuid.UUID
		user string
		want uuid.UUID
	}{
		{nil, `CORP\svc`, c},
		{&branch, "svc@corp.test", b},
		{&branch, `OTHER\svc`, a},
	} {
		if got := pickTestController(domains, x.site, x.user); got == nil || got.DeviceID != x.want {
			t.Errorf("%v %s: %+v", x.site, x.user, got)
		}
	}
	if got := pickTestController([]Domain{{Name: "corp.test", Controllers: []Candidate{{DeviceID: a}}}}, nil, `CORP\svc`); got != nil {
		t.Errorf("an offline controller was picked: %+v", got)
	}
}
