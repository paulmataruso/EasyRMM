package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "539439aa0b88b2b3d3c16b6f35d234421c2e90c4106b65c3e97c18562c4d5098",
	"job_cancel":       "af64a2ca91259bc5fbe67285e86b4398c804956eaff90e262c8459b2e9f33ca3",
	"leftovers_delete": "6c5234112d5e78a8c8186410b35f97dac67f2f4fa07fc56dc035d049a699728f",
	"leftovers_list":   "6b0c484edacfab8d8854c6ca27691a434951233d2a3f51f0cbfba9300e20517d",
	"op_close":         "73413348294559e546929af45d617ab7de5e3229e76a083d6608ddcb73b49977",
	"op_resume":        "c91b329561967894a873e7072cd28ea50bd8cd899e33aed993598dfaf90cc9a7",
	"op_rollback":      "b45f8899802d7766aa4c15a78fb5a388dbbba8a030735d8deb290348b188aa44",
	"op_status":        "5b299a844d702bf029d755d4d8c2bc904e8486a8a377d77d97a9623c674416cc",
	"runner_repair":    "4d58ce4c524aead2904934d477971c5752e8a4f843ea5d803c2d35e982d41745",
}
