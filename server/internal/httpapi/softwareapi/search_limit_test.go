package softwareapi

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/pkgsearch"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// A person who starts more than 30 searches on computers in a burst is told to
// wait, and the 31st does not reach a computer.
func TestDeviceSearchIsRateLimited(t *testing.T) {
	a := &API{}
	calls := 0
	a.UseDeviceSearch(func(context.Context, access.Caller, string, string, uuid.UUID) (*pkgsearch.Response, error) {
		calls++
		return &pkgsearch.Response{Results: []pkgsearch.Result{}, Via: pkgsearch.ViaDevice}, nil
	})
	var err error
	r := asRole(t, rbac.RoleTechnician, "/x?source=apt&q=curl") // one person
	for i := 0; i < deviceSearchBurst+1; i++ {
		err = a.packageSearch(httptest.NewRecorder(), r)
	}
	var he *httpapi.Error
	if !errors.As(err, &he) || he.Status != http.StatusTooManyRequests || calls != deviceSearchBurst {
		t.Errorf("calls %d, err %v", calls, err)
	}
}
