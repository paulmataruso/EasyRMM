package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "539439aa0b88b2b3d3c16b6f35d234421c2e90c4106b65c3e97c18562c4d5098",
	"job_cancel":       "af64a2ca91259bc5fbe67285e86b4398c804956eaff90e262c8459b2e9f33ca3",
	"leftovers_delete": "6c5234112d5e78a8c8186410b35f97dac67f2f4fa07fc56dc035d049a699728f",
	"leftovers_list":   "6b0c484edacfab8d8854c6ca27691a434951233d2a3f51f0cbfba9300e20517d",
	"op_close":         "73413348294559e546929af45d617ab7de5e3229e76a083d6608ddcb73b49977",
	"op_resume":        "aba482805815ebe9e2de97912ee7ccce3dfd63e9cf32cb15d7f0fdaba6ca319d",
	"op_rollback":      "e95ac38e7be9fe3bf7f1748873524f7b74c27130ebd9c8ee6ee59bb1b7806b53",
	"op_status":        "5b299a844d702bf029d755d4d8c2bc904e8486a8a377d77d97a9623c674416cc",
	"runner_repair":    "8a1469c9bcf278e972736646ade4eb0d4c81627064ea70391e372132bb974588",
}
