//go:build integration

package app_test

import (
	"context"
	"crypto/ed25519"
	"net/http"
	"testing"

	"github.com/google/uuid"

	agentclient "github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Get help over the real routes (ADR-0121): settings, a request sent by a
// signed agent, the queue and every action of an operator, and the person's
// answer to Connect.
func TestHTTPGetHelp(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	var site struct{ ID string }
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]any{"name": "HQ", "timezone": "UTC"}, &site)
	var token struct{ Secret string }
	admin.expect(http.StatusCreated, "POST", "/api/v1/sites/"+site.ID+"/enrollment-tokens", map[string]any{"name": "t", "expiresInDays": 7, "maxUses": 2}, &token)

	ctx := context.Background()
	ac := h.agentClient()
	key := newKey(t)
	f := facts("front-pc")
	f.Platform, f.OS = "windows", "Microsoft Windows 11 Pro"
	enr, err := ac.Enroll(ctx, token.Secret, key.Public().(ed25519.PublicKey), f)
	if err != nil {
		t.Fatal(err)
	}
	ac.SetIdentity(enr.DeviceID, key)

	orgSettings := "/api/v1/organizations/" + acme + "/help-settings"
	siteSettings := "/api/v1/sites/" + site.ID + "/help-settings"
	admin.expect(http.StatusOK, "GET", orgSettings, nil, nil)
	admin.expect(http.StatusOK, "GET", siteSettings, nil, nil)
	admin.expect(http.StatusOK, "PUT", orgSettings, map[string]any{"enabled": true, "label": "Ask us", "includeServers": false, "screenshotDays": 30}, nil)
	admin.expect(http.StatusOK, "PUT", siteSettings, map[string]any{"mode": "inherit", "label": ""}, nil)
	wantStatus(t, admin.do("PUT", orgSettings, map[string]any{"enabled": true, "screenshotDays": 0}), http.StatusUnprocessableEntity, "validation_failed")

	hb, err := ac.Heartbeat(ctx, agentproto.HeartbeatRequest{Facts: f})
	if err != nil || hb.Help == nil || !hb.Help.Enabled || hb.Help.Revision == "" {
		t.Fatalf("heartbeat help = %+v, %v", hb, err)
	}
	// The job poll is where an agent says it has Get help.
	if _, err := ac.Poll(ctx, []string{agentproto.CapHelp}, nil); err != nil {
		t.Fatal(err)
	}

	id := uuid.NewString()
	sent, err := ac.HelpSubmit(ctx, agentproto.HelpSubmit{ID: id, User: `ACME\anna`, Session: 2, Text: "The printer is offline"})
	if err != nil || sent.Reference == "" {
		t.Fatalf("submit = %+v, %v", sent, err)
	}
	if _, err := ac.HelpSubmit(ctx, agentproto.HelpSubmit{ID: uuid.NewString(), User: `ACME\anna`, Session: 2}); agentclient.Code(err) != "validation_failed" {
		t.Fatalf("an empty request: %v", err)
	}
	st, err := ac.HelpState(ctx)
	if err != nil || !st.Enabled || st.Label != "Ask us" || len(st.Requests) != 1 {
		t.Fatalf("state = %+v, %v", st, err)
	}

	var list struct{ Items []struct{ ID string } }
	admin.expect(http.StatusOK, "GET", "/api/v1/help-requests?organizationId="+acme+"&siteId="+site.ID+"&deviceId="+enr.DeviceID+"&mine=false&search=printer", nil, &list)
	if len(list.Items) != 1 || list.Items[0].ID != id {
		t.Fatalf("list = %+v", list)
	}
	wantStatus(t, admin.do("GET", "/api/v1/help-requests?siteId=x", nil), http.StatusBadRequest, "bad_request")
	wantStatus(t, admin.do("GET", "/api/v1/help-requests?state=x", nil), http.StatusUnprocessableEntity, "validation_failed")
	var count struct{ Open int }
	admin.expect(http.StatusOK, "GET", "/api/v1/help-requests/count", nil, &count)
	if count.Open != 1 {
		t.Fatalf("open = %d", count.Open)
	}

	base := "/api/v1/help-requests/" + id
	admin.expect(http.StatusOK, "GET", base, nil, nil)
	admin.expect(http.StatusOK, "POST", base+"/take", nil, nil)
	admin.expect(http.StatusOK, "POST", base+"/notes", map[string]string{"note": "toner"}, nil)

	var asked struct {
		Connect *struct{ ID, Status string }
	}
	admin.expect(http.StatusOK, "POST", base+"/connect", nil, &asked)
	if asked.Connect == nil || asked.Connect.Status != "waiting" {
		t.Fatalf("asked = %+v", asked)
	}
	wantStatus(t, admin.do("POST", base+"/connect/unasked", nil), http.StatusConflict, "help_no_silence")
	if err := ac.HelpAnswer(ctx, agentproto.HelpConnectAnswer{ID: asked.Connect.ID, Answer: agentproto.HelpUnavailable, User: `ACME\anna`}); err != nil {
		t.Fatal(err)
	}
	admin.expect(http.StatusOK, "POST", base+"/connect/unasked", nil, nil)

	admin.expect(http.StatusOK, "DELETE", base+"/screenshots", nil, nil)
	wantStatus(t, admin.do("GET", base+"/screenshots/"+uuid.NewString(), nil), http.StatusNotFound, "not_found")
	wantStatus(t, admin.do("GET", base+"/screenshots/x", nil), http.StatusNotFound, "not_found")
	admin.expect(http.StatusOK, "POST", base+"/close", map[string]string{"message": "Fixed."}, nil)
	admin.expect(http.StatusOK, "POST", base+"/reopen", nil, nil)
	for _, path := range []string{"/take", "/reopen", "/connect"} {
		wantStatus(t, admin.do("POST", "/api/v1/help-requests/"+uuid.NewString()+path, nil), http.StatusNotFound, "not_found")
	}
}
