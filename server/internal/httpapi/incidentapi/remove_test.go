package incidentapi

import (
	"context"
	"encoding/json"
	"net/http/httptest"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/tlsauthority"
)

func TestAuthorityViewShowsThePatchAgentsAndTheRemoval(t *testing.T) {
	f := &fakeAuthority{}
	a := &API{authority: f}
	w := httptest.NewRecorder()
	h := a.authorityDo(func(ctx context.Context, by audit.Actor, _ bool) (tlsauthority.Status, error) {
		return f.Remove(ctx, by)
	})
	if err := h(w, httptest.NewRequest("POST", "/x", nil)); err != nil {
		t.Fatal(err)
	}
	var v authorityView
	if err := json.Unmarshal(w.Body.Bytes(), &v); err != nil {
		t.Fatal(err)
	}
	if v.Patch != (patchCount{1, 2, 3}) || v.Removal == nil || v.Removal.Remaining != 4 || v.Removal.Total != 9 || v.Removal.Old != "aa" {
		t.Errorf("view %s", w.Body)
	}
	if len(f.calls) != 1 || f.calls[0] != "remove" {
		t.Errorf("calls %v", f.calls)
	}
}
