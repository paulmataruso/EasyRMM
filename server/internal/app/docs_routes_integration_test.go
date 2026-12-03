//go:build integration

package app_test

import (
	"bytes"
	"io"
	"net/http"
	"strings"
	"testing"
)

// docsRoutes are the documentation routes that take an ID in the path and a
// JSON body or none.
var docsRoutes = []struct {
	method, path string
	json         bool
}{
	{"GET", "/api/v1/attachments/{id}", false},
	{"GET", "/api/v1/attachments/{id}/content", false},
	{"GET", "/api/v1/attachments/{id}/preview", false},
	{"GET", "/api/v1/attachments/{id}/thumbnail", false},
	{"DELETE", "/api/v1/attachments/{id}", false},
	{"POST", "/api/v1/attachments/{id}/restore", false},
	{"GET", "/api/v1/organizations/{id}/documentation/usage", false},
	{"PUT", "/api/v1/organizations/{id}/documentation/quota", true},
	{"GET", "/api/v1/organizations/{id}/vlans", false},
	{"POST", "/api/v1/organizations/{id}/vlans", true},
	{"PUT", "/api/v1/vlans/{id}", true},
	{"DELETE", "/api/v1/vlans/{id}", false},
	{"GET", "/api/v1/organizations/{id}/subnets", false},
	{"POST", "/api/v1/organizations/{id}/subnets", true},
	{"PUT", "/api/v1/subnets/{id}", true},
	{"DELETE", "/api/v1/subnets/{id}", false},
	{"GET", "/api/v1/subnets/{id}/devices", false},
	{"GET", "/api/v1/organizations/{id}/ip-assignments", false},
	{"POST", "/api/v1/organizations/{id}/ip-assignments", true},
	{"PUT", "/api/v1/ip-assignments/{id}", true},
	{"DELETE", "/api/v1/ip-assignments/{id}", false},
	{"GET", "/api/v1/organizations/{id}/internet-connections", false},
	{"PUT", "/api/v1/assets/{id}/internet-connection", true},
	{"PUT", "/api/v1/custom-fields/{id}", true},
	{"DELETE", "/api/v1/custom-fields/{id}", false},
	{"GET", "/api/v1/organizations/{id}/custom-fields", false},
	{"POST", "/api/v1/organizations/{id}/custom-fields", true},
	{"POST", "/api/v1/organizations/{id}/contacts/import", false},
	{"POST", "/api/v1/organizations/{id}/assets/import", false},
	{"GET", "/api/v1/organizations/{id}/contacts/export", false},
	{"GET", "/api/v1/organizations/{id}/assets/export", false},
	{"GET", "/api/v1/pages/{id}", false},
	{"PATCH", "/api/v1/pages/{id}", true},
	{"DELETE", "/api/v1/pages/{id}", false},
	{"POST", "/api/v1/pages/{id}/restore", false},
	{"POST", "/api/v1/pages/{id}/move", true},
	{"GET", "/api/v1/pages/{id}/links", false},
	{"PUT", "/api/v1/pages/{id}/links", true},
	{"GET", "/api/v1/assets/{id}/pages", false},
	{"GET", "/api/v1/pages/{id}/revisions", false},
	{"GET", "/api/v1/pages/{id}/revisions/1", false},
	{"POST", "/api/v1/pages/{id}/revisions/1/restore", true},
	{"POST", "/api/v1/pages/{id}/revisions/1/redact", true},
	{"DELETE", "/api/v1/organizations/{id}/pages/trash", false},
	{"POST", "/api/v1/organizations/{id}/pages/redact-history", true},
	{"GET", "/api/v1/organizations/{id}/documentation/export", false},
	{"GET", "/api/v1/credentials/{id}", false},
	{"PATCH", "/api/v1/credentials/{id}", true},
	{"DELETE", "/api/v1/credentials/{id}", false},
	{"POST", "/api/v1/credentials/{id}/secret", true},
	{"POST", "/api/v1/organizations/{id}/credentials/export", true},
	{"POST", "/api/v1/organizations/{id}/credentials/import", true},
	{"POST", "/api/v1/organizations/{id}/credentials/rotate-key", false},
	{"GET", "/api/v1/credential-references/{id}", false},
	{"PATCH", "/api/v1/credential-references/{id}", true},
	{"DELETE", "/api/v1/credential-references/{id}", false},
	{"PATCH", "/api/v1/organizations/{id}", true},
	{"PATCH", "/api/v1/sites/{id}", true},
	{"PATCH", "/api/v1/contacts/{id}", true},
	{"PATCH", "/api/v1/assets/{id}", true},
}

// TestDocumentationRouteErrors sends every documentation route a path that is
// no ID, a body that is no JSON, and an ID that names nothing, and expects
// each to answer with an error that says so and never with a success or a
// server error.
func TestDocumentationRouteErrors(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	const nothing = "00000000-0000-4000-8000-000000000000"
	send := func(method, path string, body string, jsonBody bool) response {
		return admin.do(method, path, nil, func(r *http.Request) {
			if body != "" {
				r.Body = io.NopCloser(bytes.NewReader([]byte(body)))
				r.ContentLength = int64(len(body))
				if jsonBody {
					r.Header.Set("Content-Type", "application/json")
				}
			}
		})
	}
	for _, rt := range docsRoutes {
		bad := send(rt.method, strings.ReplaceAll(rt.path, "{id}", "not-an-id"), "", false)
		if bad.status != http.StatusBadRequest && bad.status != http.StatusUnprocessableEntity && bad.status != http.StatusNotFound && bad.status != http.StatusUnsupportedMediaType {
			t.Errorf("%s %s with a bad ID: %d %s", rt.method, rt.path, bad.status, bad.body)
		}
		missing := strings.ReplaceAll(rt.path, "{id}", nothing)
		if rt.json {
			r := send(rt.method, missing, "{", true)
			if r.status != http.StatusBadRequest && r.status != http.StatusUnprocessableEntity {
				t.Errorf("%s %s with broken JSON: %d %s", rt.method, rt.path, r.status, r.body)
			}
			r = send(rt.method, missing, "{}", true)
			if r.status >= 500 || r.status == http.StatusOK || r.status == http.StatusCreated || r.status == http.StatusNoContent {
				t.Errorf("%s %s with an empty body for nothing: %d %s", rt.method, rt.path, r.status, r.body)
			}
			continue
		}
		r := send(rt.method, missing, "", false)
		if r.status >= 500 || r.status == http.StatusOK || r.status == http.StatusCreated || r.status == http.StatusNoContent {
			t.Errorf("%s %s for nothing: %d %s", rt.method, rt.path, r.status, r.body)
		}
	}
	// The routes that take no ID in the path.
	for _, rt := range []struct{ method, path, body string }{
		{"GET", "/api/v1/attachments", ""},
		{"GET", "/api/v1/attachments?subject=site:" + nothing, ""},
		{"GET", "/api/v1/attachments?subject=asset:" + nothing, ""},
		{"GET", "/api/v1/attachments?subject=organization:" + nothing, ""},
		{"POST", "/api/v1/attachments?subject=site:" + nothing, ""},
		{"POST", "/api/v1/attachments?subject=asset:" + nothing + "&replaces=bad", ""},
		{"PUT", "/api/v1/documentation/storage-limit", "{"},
		{"POST", "/api/v1/custom-fields", "{"},
		{"POST", "/api/v1/ip-assignments", "{"},
		{"GET", "/api/v1/custom-field-values", ""},
		{"PATCH", "/api/v1/sites/" + nothing, `{"customFields":{"a":"b"}}`},
		{"PATCH", "/api/v1/organizations/" + nothing, `{"customFields":{"a":"b"}}`},
		{"GET", "/api/v1/pages", ""},
		{"GET", "/api/v1/pages?subject=device:" + nothing, ""},
		{"GET", "/api/v1/pages?subject=site:" + nothing, ""},
		{"POST", "/api/v1/pages?subject=organization:" + nothing, `{"title":"t"}`},
		{"POST", "/api/v1/pages?subject=nothing:" + nothing, `{"title":"t"}`},
		{"GET", "/api/v1/search", ""},
		{"GET", "/api/v1/search?q=ab", ""},
		{"GET", "/api/v1/search?q=firewall&organizationId=" + nothing, ""},
		{"GET", "/api/v1/credentials", ""},
		{"GET", "/api/v1/credentials?subject=site:" + nothing, ""},
		{"POST", "/api/v1/credentials?subject=organization:" + nothing, `{"name":"n","secret":"s"}`},
		{"GET", "/api/v1/custom-field-values?subject=contact:" + nothing, ""},
		{"GET", "/api/v1/custom-field-values?subject=asset:" + nothing, ""},
		{"GET", "/api/v1/custom-field-values?subject=organization:" + nothing, ""},
	} {
		r := send(rt.method, rt.path, rt.body, true)
		if r.status < 400 && !(rt.method == "GET" && rt.path == "/api/v1/attachments") {
			t.Errorf("%s %s: %d %s", rt.method, rt.path, r.status, r.body)
		}
		if r.status >= 500 {
			t.Errorf("%s %s: %d %s", rt.method, rt.path, r.status, r.body)
		}
	}
}
