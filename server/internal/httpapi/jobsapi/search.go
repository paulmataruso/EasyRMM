package jobsapi

import (
	"net/http"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
)

// How often one person may search a computer's package manager: 30 a minute
// (ADR-0105 section 3.5). Each search is a job on a real computer.
const (
	searchBurst   = 30
	searchEvery   = 2 * time.Second
	searchCallers = 10000
)

var errTooManySearches = &httpapi.Error{Status: http.StatusTooManyRequests, Code: "rate_limited",
	Message: "You are searching too fast. Wait a moment and try again.", RetryAfter: searchEvery}

func newSearchLimiter() *auth.KeyedLimiter {
	return auth.NewKeyedLimiter(searchEvery, searchBurst, searchCallers)
}

// deviceSearch answers GET /api/v1/software/package-search/device: the
// packages a computer's own package manager finds for a term (WP-S2). Query:
// source (apt, dnf, choco or winget), q, deviceId (optional: the server
// chooses an online computer of the right platform the caller may manage
// software on), feed (optional, Chocolatey only). The term is neither logged
// nor audited. The answer is {results, via: "device", deviceId, deviceName,
// truncated, note}.
func (a *API) deviceSearch(w http.ResponseWriter, r *http.Request) error {
	c := httpapi.Caller(r)
	if !a.searches.Allow(c.Actor.ID.String()) {
		return errTooManySearches
	}
	id, err := httpapi.QueryID(r, "deviceId")
	if err != nil {
		return err
	}
	q := r.URL.Query()
	res, err := a.svc.SearchOnDevice(r.Context(), c, jobs.SearchInput{
		Source: q.Get("source"), Q: q.Get("q"), DeviceID: id, Feed: q.Get("feed"),
	})
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, res)
	return nil
}
