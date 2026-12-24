package trmmimport

import (
	"errors"
	"net/http"
	"regexp"
	"strconv"
)

// The fixed list of calls EasyRMM makes to TacticalRMM (ADR-0123, section 1).
// A request is built only by the constructors below, and the transport refuses
// any request that does not match one of the patterns, so no other method or
// path can reach TRMM, whatever a caller passes. TestCallsMatchTheADR fails
// when this list and the ADR's table differ.

// call is one request: its method and its path with the query.
type call struct {
	method string
	target string
	// name is how messages name the call.
	name string
}

// CallList is the list as the ADR's table writes it, with <id> and
// <agent_id> standing for the values.
var CallList = []string{
	"GET /core/dashinfo/",
	"GET /clients/",
	"GET /clients/sites/",
	"GET /agents/?site=<id>&detail=true",
	"GET /agents/<agent_id>/",
	"POST /scripts/<agent_id>/test/",
}

// allowedCalls are the patterns the transport lets through, in CallList's
// order.
var allowedCalls = []*regexp.Regexp{
	regexp.MustCompile(`^GET /core/dashinfo/$`),
	regexp.MustCompile(`^GET /clients/$`),
	regexp.MustCompile(`^GET /clients/sites/$`),
	regexp.MustCompile(`^GET /agents/\?site=[1-9][0-9]{0,17}&detail=true$`),
	regexp.MustCompile(`^GET /agents/[A-Za-z0-9]{30,64}/$`),
	regexp.MustCompile(`^POST /scripts/[A-Za-z0-9]{30,64}/test/$`),
}

// allowed says whether method and target (the path with its query) are a call
// of the list.
func allowed(method, target string) bool {
	for _, re := range allowedCalls {
		if re.MatchString(method + " " + target) {
			return true
		}
	}
	return false
}

// agentIDPattern is a TRMM agent ID: 40 random letters in TRMM's agents,
// accepted as 30 to 64 letters and digits. Nothing that is a path of its own
// (bulkrecovery, history, notes, …) has that form.
var agentIDPattern = regexp.MustCompile(`^[A-Za-z0-9]{30,64}$`)

// ValidAgentID says whether s is a TRMM agent ID.
func ValidAgentID(s string) bool { return agentIDPattern.MatchString(s) }

var errBadCall = errors.New("trmmimport: not a call EasyRMM makes to TacticalRMM")

func callDashInfo() call {
	return call{method: http.MethodGet, target: "/core/dashinfo/", name: "GET /core/dashinfo/"}
}

func callClients() call {
	return call{method: http.MethodGet, target: "/clients/", name: "GET /clients/"}
}

func callSites() call {
	return call{method: http.MethodGet, target: "/clients/sites/", name: "GET /clients/sites/"}
}

func callSiteAgents(site int64) (call, error) {
	if site <= 0 || site > 1e17 {
		return call{}, errBadCall
	}
	return call{method: http.MethodGet, target: "/agents/?site=" + strconv.FormatInt(site, 10) + "&detail=true",
		name: "GET /agents/?site=" + strconv.FormatInt(site, 10)}, nil
}

func callAgent(agentID string) (call, error) {
	if !ValidAgentID(agentID) {
		return call{}, errBadCall
	}
	return call{method: http.MethodGet, target: "/agents/" + agentID + "/", name: "GET /agents/<agent_id>/"}, nil
}

func callRunScript(agentID string) (call, error) {
	if !ValidAgentID(agentID) {
		return call{}, errBadCall
	}
	return call{method: http.MethodPost, target: "/scripts/" + agentID + "/test/", name: "POST /scripts/<agent_id>/test/"}, nil
}
