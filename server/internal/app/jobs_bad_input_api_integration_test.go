//go:build integration

package app_test

import (
	"testing"

	"github.com/google/uuid"
)

// Every job route that takes an id in its path or a body refuses an id that is not one, a body of
// another shape and an id that names nothing, with a 4xx and never a 5xx: the console sees a
// clear refusal, not a server error.
func TestJobRoutesRefuseBadIdsAndBodies(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	missing := uuid.NewString()
	const bad = "not-an-id"
	for _, r := range []struct{ method, path string }{
		{"GET", "/api/v1/devices/" + bad + "/hardening/guards"},
		{"POST", "/api/v1/devices/" + bad + "/hardening/guard/keep"},
		{"POST", "/api/v1/devices/" + bad + "/winmod/run"},
		{"POST", "/api/v1/devices/" + missing + "/winmod/run"},
		{"POST", "/api/v1/devices/" + bad + "/registry/query"},
		{"POST", "/api/v1/devices/" + missing + "/registry/query"},
		{"GET", "/api/v1/devices/" + bad + "/registry/changes"},
		{"GET", "/api/v1/devices/" + missing + "/registry/changes"},
		{"POST", "/api/v1/job-runs/" + bad + "/registry/undo"},
		{"POST", "/api/v1/jobs/" + bad + "/registry/undo-all"},
		{"POST", "/api/v1/registry/masked/" + bad + "/reveal"},
		{"POST", "/api/v1/jobs/" + bad + "/registry/remove-data"},
		{"GET", "/api/v1/jobs/" + bad + "/registry/export"},
		{"GET", "/api/v1/job-runs/" + bad + "/export"},
		{"POST", "/api/v1/devices/" + bad + "/eventlog"},
		{"POST", "/api/v1/devices/" + missing + "/eventlog"},
		{"GET", "/api/v1/job-runs/" + bad + "/eventlog"},
		{"POST", "/api/v1/devices/" + bad + "/eventlog/manage"},
		{"POST", "/api/v1/devices/" + missing + "/eventlog/manage"},
		{"POST", "/api/v1/registry/bulk-change"},
	} {
		// An empty object, and a body that is not an object at all.
		for _, body := range []any{map[string]any{}, "not an object"} {
			resp := admin.do(r.method, r.path, body)
			if resp.status < 400 || resp.status >= 500 {
				t.Errorf("%s %s with %v: status %d, want a 4xx refusal", r.method, r.path, body, resp.status)
			}
		}
	}
}
