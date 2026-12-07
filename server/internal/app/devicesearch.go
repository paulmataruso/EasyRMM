package app

import (
	"context"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/pkgsearch"
)

// deviceSearch is the search on a computer behind the one package-search
// route (ADR-0106): it asks the jobs service and gives the answer in the
// route's shape. The computer named is the one that answered.
func deviceSearch(svc *jobs.Service) func(ctx context.Context, c access.Caller, source, q string, device uuid.UUID) (*pkgsearch.Response, error) {
	return func(ctx context.Context, c access.Caller, source, q string, device uuid.UUID) (*pkgsearch.Response, error) {
		res, err := svc.SearchOnDevice(ctx, c, jobs.SearchInput{Source: source, Q: q, DeviceID: device})
		if err != nil {
			return nil, err
		}
		out := &pkgsearch.Response{Results: make([]pkgsearch.Result, 0, len(res.Results)), Via: pkgsearch.ViaDevice, Truncated: res.Truncated, Note: res.Note}
		for _, it := range res.Results {
			out.Results = append(out.Results, pkgsearch.Result{ID: it.ID, Name: it.Name, Version: it.Version, Publisher: it.Publisher, Summary: it.Summary, Source: it.Source})
		}
		if res.DeviceID != uuid.Nil {
			out.DeviceID, out.DeviceName = res.DeviceID.String(), res.DeviceName
		}
		return out, nil
	}
}
