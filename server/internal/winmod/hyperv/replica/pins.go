package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":     "36701653fcb9a0a45d80fe023a17ff24b21b312cde6cddca5cc795c9044361e8",
	"replica_enable":             "f1850f53206b8960faad5f53a0f36029c3905ed23d7163ebf2ebcdd7f48ae911",
	"replica_failover_complete":  "f7fe88b322c8f2885431420e09d57511576f24869c9a76dc7a32f76dce712a26",
	"replica_failover_planned":   "d4aefcf0a6d55998e706de1fc7677dec91e2e28364460dbb33213246238335d7",
	"replica_failover_rollback":  "4409d2e4fba0dfeeb38b607ee7d962ffd533d34bc1dda1274aab9fc0389d1ec6",
	"replica_failover_test":      "693ac7a5ded7b2c20dddf6c0c659eabe4c0633f47880ba21a50debecdf1fff37",
	"replica_failover_unplanned": "9f78593e641a157d71572ccee5c3bfd2260d504f973075fe7d02f0ec5d7b122a",
	"replica_recovery_points":    "5c4cac1d5516ebebc9f7e0702d11f1f3b334ecc5f39f33790412ae1a87b2a663",
	"replica_remove":             "70e6eb2f7860a49b52036fbb294fcb05f0e3949b8dee29d5e27af650d3a5c654",
	"replica_resume":             "3b42f9b7a32eb018c3ab0a0d8d76254e2a5463db498c0a556e0fb9c340b7cd20",
	"replica_resync":             "562ca21ddcc863952d9e86fae96ccc4daf71f7cfd12364a992ff0232165f0e2e",
	"replica_reverse":            "c95ebd9eb5857665be11234b02bba791eb98c68500f9ff0cca941d10241be9f3",
	"replica_status":             "ebd5d6513021ebd5d0c242c0d1d33b99a619cd9405c8b4890d835b17a3970cee",
	"replica_suspend":            "04dcdb10a50e21e504a6fe9156ba580aa626ace7f37d60ea13716719550a4ea5",
	"replica_unconfigure_host":   "54be43956b1984738faff1bf2b3285a2f8237975dd738bca07d63701e6cfbdf7",
}
