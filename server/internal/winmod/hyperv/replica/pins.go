package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":     "f4061ad0858027bfc8b3312f56c3cb42d0b18786f07eef5d684e2159ba01b164",
	"replica_enable":             "a37754621202171b87d51227a12bb44f9f705dc35587bb8fb4aaf6c1f851811a",
	"replica_failover_complete":  "3fe291569deb1fc06933d3fdc2b1dcd78582c74c1b068b69fb2332ae794405cd",
	"replica_failover_planned":   "b6c1618700bdbdbe7618b3d231838e1a0d7b91215d03d241094537db7ace33da",
	"replica_failover_rollback":  "f369621f7a7e15085a8f7d48c4102f15f57547d1e9c69ff1694ec3673e03645b",
	"replica_failover_test":      "538e10e7ed51826d4e6cbd0c1bead749eed3f3d4b43fcde13e2ada4e3619c3af",
	"replica_failover_unplanned": "04368620539859d07eac7f1eff7b56b12782a5f0f5e18d13f8115e2c9a237eb0",
	"replica_recovery_points":    "4bc8dddb7737bc51db14d59b8b19f0cb1b67d859f61d7baf40f4a303cf98e5e8",
	"replica_remove":             "096745111f538c60990c4169859613c3fe84299a343110a8f8b8e7a6dd0f3c63",
	"replica_resume":             "55f6b4328760fa6b34188044e42979638c9eae481d3d6aade1bd5b84a59a83e1",
	"replica_resync":             "59455a8428f8f62e8388189ace14b5e2ffd1a7fb1be184fcc872edfa6d2b4746",
	"replica_reverse":            "8bc86a121f1c9e1e09b345022a661a252c99f24fb34bf432d701ba90dc65943a",
	"replica_status":             "386c5befcc865a53f9bee5dac57a0be7dc60bf3f6342516f89fc9abb3fd56319",
	"replica_suspend":            "b126df4de5b0c643b03af58b5f289c2a83c0edcbba8fd0fc827b0ac03ff83bf6",
	"replica_unconfigure_host":   "57831b1be0ffb4c014d28d63cdf01dd9f6827c801409a998a3a549901eee4817",
}
