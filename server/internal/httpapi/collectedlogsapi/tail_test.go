package collectedlogsapi

import (
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"

	"github.com/google/uuid"
)

func TestFleetQueryOfReadsTheFiltersOfTheLiveView(t *testing.T) {
	o, s, d := uuid.New(), uuid.New(), uuid.New()
	r := httptest.NewRequest("GET", "/api/v1/logs/stream?organizations="+o.String()+"&sites="+s.String()+"&devices="+d.String()+
		"&sources=linux.nginx,%20linux.bind&apps=nginx&os=linux&levels=error,warn&codes=502&q=%20timed%20out%20&user=bob", nil)
	q, err := fleetQueryOf(r)
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(q.Orgs, []uuid.UUID{o}) || !reflect.DeepEqual(q.Sites, []uuid.UUID{s}) || !reflect.DeepEqual(q.Devices, []uuid.UUID{d}) {
		t.Fatalf("scope: %+v", q)
	}
	if !reflect.DeepEqual(q.Sources, []string{"linux.nginx", "linux.bind"}) || !reflect.DeepEqual(q.Apps, []string{"nginx"}) || q.OS != "linux" ||
		!reflect.DeepEqual(q.Levels, []string{"error", "warn"}) || !reflect.DeepEqual(q.Codes, []string{"502"}) || q.Text != "timed out" || q.User != "bob" {
		t.Fatalf("filters: %+v", q)
	}
}

func TestIDListsAreCheckedAndBounded(t *testing.T) {
	r := httptest.NewRequest("GET", "/x?devices=not-an-id", nil)
	if _, err := idList(r, "devices", 5); err == nil {
		t.Error("a bad id was accepted")
	}
	many := make([]string, 6)
	for i := range many {
		many[i] = uuid.NewString()
	}
	r = httptest.NewRequest("GET", "/x?devices="+strings.Join(many, ","), nil)
	if _, err := idList(r, "devices", 5); err == nil {
		t.Error("more ids than allowed were accepted")
	}
	if ids, err := idList(httptest.NewRequest("GET", "/x", nil), "devices", 5); err != nil || ids != nil {
		t.Errorf("no ids: %v %v", ids, err)
	}
}
