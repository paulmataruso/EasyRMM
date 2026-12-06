package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "48190f54eb4b9444ac90f0693cd4a794651cc8525200292f44dae54b26f309ca",
	"job_cancel":       "cdfe8d0b6c726b9f233bcd771dc293fd731839ea23f46bf9db0c8d45dc3e8a16",
	"leftovers_delete": "a65601b8e58f43cf314c08ab84de119c1a91596a7d355fbcbe398ba0fc0ca052",
	"leftovers_list":   "0c62a06410e7ae98f309e47fcd0b8031d4cdda277dd3db7790f3407916bf6f43",
	"op_close":         "c632ab2808eff5efeda195b8ea84d5124dbda046fb4c5366bc5d02206b33a501",
	"op_resume":        "7e5c06363a5aa0c9a84b8b8575c2af29dfd3f1dc9f55e7c3299dfd90c6ba1420",
	"op_rollback":      "9e8a4ec43380ae7704e1b3c68a08e4f2f171e56431fbb3eac82f9639675eda37",
	"op_status":        "ae69e3df8f0715d8ed075a7698b9c583f57f2b39821521b4f36dd7eb19fd47f6",
	"runner_repair":    "de2637d986161a6e7387d40b91a861c5f850e12ae58a4ff6a391174c8d54674b",
}
