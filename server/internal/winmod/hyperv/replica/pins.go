package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":     "bc642dc2024764d2114bc8ad0d0b5ae822b8e853fa8cc3bb30b182875eb59ded",
	"replica_enable":             "a06522b7a8e59995a8745d2d34242fd69bfe8f348a734d5a5600b6c041c6041d",
	"replica_failover_complete":  "9d00404e67ef784d9e14386368f6790c4b1988bcdb14a1c5349b055e56191b39",
	"replica_failover_planned":   "3ee197c171898e278cbfb8a39e30e204069027957346bd217ee3fcae2a8b3b0f",
	"replica_failover_rollback":  "f2ce4847bb3983bb47363b962be57607b2d49126314c5eec44f3763742de4d6e",
	"replica_failover_test":      "6e43eb75c21ee752d1e924fcaef29f838d3c230c2dfe772818082f199cede573",
	"replica_failover_unplanned": "7850441a4f77e111da8989b4028cf98dc069cbc1d79c0796f1a050d7a80edd05",
	"replica_recovery_points":    "1455335a3c1250f3e0d817061fa401537649bc8f8dbcf68a68e9048f09590c80",
	"replica_remove":             "8554568c3091de74007f5fc8925fb34104eaf4f598e773a231fa3bce130e8adb",
	"replica_resume":             "f63c9d7d7264dfa31cf15d905796fafdf1909df91ab860ae1baa2e3a1a29887b",
	"replica_resync":             "e2a90470929835b66e7074c28ab420a1e1b0efcbe48571d00464946b036ca5d1",
	"replica_reverse":            "7257cbdb7b130d26b5780ec4d05f3496684122b4210f32763e65c58eb9dfa31c",
	"replica_status":             "9eeb288a0aaccf17e3ab9e139205576df8d8930df7efa097c108a8500beeac10",
	"replica_suspend":            "fd183f02bc3dbbe7d589e56f07d66e812081bddfb027368d09723b2b95434907",
	"replica_unconfigure_host":   "5e054a6835db6c1d7fc94aa585de1559bc5b05da5547a84c6d14fb48ad0758f1",
}
