package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":   "8766dd094ad0c1ab0fa5f5f859b3ebdd2fbbc4dade3584efd5b724fde58ab008",
	"replica_enable":           "59f7e898d1fcca28e247860acf9b5bec73f2bf01d0da8747755ec9a72b930e64",
	"replica_failover_planned": "c906433fe8da897bf812ff779bde8e3ba4096633aca8aef4fb68b589bc04114b",
	"replica_failover_test":    "a841c8a28a7eddb5603470ee2b0cf3261ca1cf698da3cea8143aa3c583c910d3",
	"replica_remove":           "fa73d11937e1f46adeae8a9b61677c1846672aefdad6d6e28b2da9278843d53e",
	"replica_reverse":          "7130d02ff9e287dbd81dbba7bc5e74ceb1b424f28dfd5e2ba122bc8a3f8b6725",
	"replica_status":           "3f0fb3c6b9a0079199f16da728df60b24c39c784de5348f40b18ebce14f3647e",
}
