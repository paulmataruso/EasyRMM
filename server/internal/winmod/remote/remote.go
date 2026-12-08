// Package remote is the catalog of the Remote Desktop app's device relay (ADR-0107): the two native actions that open and close a
// relay from a Windows computer's agent to its own Remote Desktop listener on 127.0.0.1. The module has no toggle and is not
// in modules.Catalog (modules.Remote is a non-role module), so the jobs service checks the development scope and nothing else;
// the session code (server/internal/hyperv/relay) decides who may open one and pushes the job.
package remote

import (
	"regexp"
	"time"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// Native handler names: the agent's hvrelay natives.
const (
	NativeRDPOpen  = hvaccess.ActionRemoteRDPRelayOpen
	NativeRDPClose = hvaccess.ActionRemoteRDPRelayClose
)

// keep is how long a relay job's record stays in the history, and wait how long the server waits for the job's quick answer.
const (
	keep = 7 * 24 * time.Hour
	wait = 15 * time.Second
)

// streamURL is the agent stream's path the server gives the agent: the relay's own session, with a lowercase session ID.
var streamURL = regexp.MustCompile(`^/api/agent/v1/hyperv/relay/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

// Actions are the module's two actions. They are Quick: the relay outlives the job. They take no VM, address or port: the agent
// reads its own Remote Desktop port and refuses anything else.
func Actions() []winmod.Action {
	open := winmod.Action{
		Module: modules.Remote, Name: hvaccess.ActionRemoteRDPRelayOpen, Label: "Open a relay to this computer's remote desktop", Version: 1,
		Native: NativeRDPOpen,
		Params: []winmod.Param{
			{Name: "sessionId", Type: winmod.GUID, Required: true},
			{Name: "streamUrl", Type: winmod.Text, Required: true, Max: 300, Pattern: streamURL},
			{Name: "token", Type: winmod.Text, Required: true, Secret: true, Min: 16, Max: 256},
		},
		Permission: rbac.PermRemoteDesktop,
		Timeout:    25, Keep: keep, Changes: true, Quick: true, Wait: wait,
		Decode: winmod.Typed[hvaccess.RDPRelayOpenResult](),
	}
	closeRelay := winmod.Action{
		Module: modules.Remote, Name: hvaccess.ActionRemoteRDPRelayClose, Label: "Close a relay to this computer's remote desktop", Version: 1,
		Native:     NativeRDPClose,
		Params:     []winmod.Param{{Name: "sessionId", Type: winmod.GUID, Required: true}},
		Permission: rbac.PermRemoteDesktop,
		Timeout:    10, Keep: keep, Changes: true, Quick: true, Wait: wait,
		Decode: winmod.Typed[hvaccess.RDPRelayCloseResult](),
	}
	return []winmod.Action{open, closeRelay}
}
