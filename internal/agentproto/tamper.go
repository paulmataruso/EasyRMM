package agentproto

// Windows agent tamper protection (ADR-0116).

// PathTamper is where the agent reports an attempt on its own protection. It
// is signed like the heartbeat and answers 204.
const PathTamper = "/api/agent/v1/tamper"

// TamperProtection is the organization's tamper-protection state, carried by
// the heartbeat answer to Windows devices whose organization has it on.
type TamperProtection struct {
	Enabled bool `json:"enabled"`
	// UninstallHash is argon2id(password, Salt); the agent verifies a typed
	// code against it offline. Empty when no password is set.
	UninstallHash string `json:"uninstallHash,omitempty"` // base64
	Salt          string `json:"salt,omitempty"`          // base64
	Params        string `json:"params,omitempty"`        // TamperParams
}

// TamperParams names the argon2id cost of TamperProtection.UninstallHash:
// time 1, memory 64 MiB, 4 threads, a 32-byte key.
const TamperParams = "argon2id$t=1,m=65536,p=4,k=32"

// TamperReport is what the agent sends to PathTamper.
type TamperReport struct {
	Kind   string `json:"kind"`             // one of the Tamper constants
	At     string `json:"at"`               // RFC3339
	Detail string `json:"detail,omitempty"` // e.g. "EasyRMMAgent start type set to Disabled"
	Actor  string `json:"actor,omitempty"`  // best effort from the Security log; often empty
}

// The kinds of a TamperReport.
const (
	TamperServiceStopped     = "service_stopped"
	TamperServiceDisabled    = "service_disabled"
	TamperServiceDeleted     = "service_deleted"
	TamperProtectionReverted = "protection_reverted" // DACL or ARP flag put back by hand
	TamperUninstallBlocked   = "uninstall_blocked"   // uninstall attempted without a valid code
)

// ValidTamperKind reports whether k is one of the kinds above.
func ValidTamperKind(k string) bool {
	switch k {
	case TamperServiceStopped, TamperServiceDisabled, TamperServiceDeleted, TamperProtectionReverted, TamperUninstallBlocked:
		return true
	}
	return false
}
