package eptest

import (
	"fmt"
	"net/http"
	"slices"
)

// RepairWindowsUpdate, as the engine takes it (JobService.CreateAsync): a
// Windows endpoint whose agent declares the repair-windows-update
// capability, no job of the type waiting already, and a payload that is only
// "resetStore". The job's per-step results come back in its diagnostics,
// which SetJobResult sets.

// windowsUpdateHealth is the detail's windowsUpdateHealth: null while
// nothing is wrong.
func (e *Endpoint) windowsUpdateHealth() any {
	if e.WindowsUpdateHealth == nil {
		return nil
	}
	return e.WindowsUpdateHealth
}

// repairWindowsUpdate answers POST /api/v1/endpoints/{id}/repair-windows-update.
func (s *Server) repairWindowsUpdate(w http.ResponseWriter, e *Endpoint, body map[string]any) {
	switch {
	case e.Status != "Active":
		problem(w, 409, "endpoint_not_active", fmt.Sprintf("%s is not active.", e.Hostname))
		return
	case !e.Windows:
		problem(w, 409, "not_supported_on_platform", fmt.Sprintf("%s is not a Windows endpoint, so Windows Update cannot be repaired on it.", e.Hostname))
		return
	case e.CannotRepairWindowsUpdate:
		problem(w, 409, "agent_upgrade_required", fmt.Sprintf("The EasyPatch agent on %s cannot repair Windows Update. Update it first.", e.Hostname))
		return
	}
	for _, j := range s.jobs {
		if j.Endpoint == e.ID && j.Type == "RepairWindowsUpdate" && slices.Contains(dedupeStatuses, j.Status) {
			w.Header().Set("Content-Type", "application/problem+json")
			w.WriteHeader(http.StatusConflict)
			_ = jsonEncode(w, map[string]any{"status": 409, "code": "duplicate_job", "detail": "An identical job is already queued or running for this endpoint.", "existingJobId": j.ID})
			return
		}
	}
	j := s.newJob(e, "RepairWindowsUpdate", nil)
	j.ResetStore, _ = body["resetStore"].(bool)
	w.Header().Set("Location", "/api/v1/jobs/"+j.ID.String())
	reply(w, 202, j.summary())
}
