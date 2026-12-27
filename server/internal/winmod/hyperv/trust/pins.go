package trust

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_trust_grant":    "6e6697924a29c5eb786022e7f30802625290ce2ff62cc1a8e672932914d6ae8d",
	"host_trust_revoke":   "f95a77a7daeb1a81c08fac1335e747c034528d701b6cf41eb23c53907b706b7e",
	"host_trust_status":   "85563ef70de9d718bfbf4ba530fc8189dfbb439c2145209b9f8d5ca825190fab",
	"migration_configure": "51127d326a528391e12897ca60a56269b55574652fe346cc3c9cfe738cb09ef9",
}
