package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":     "fb76600c73a66a9511f10c275729c0cc794d4e6dbbba8e560892dc8f7b789fc7",
	"replica_enable":             "adec73c833c6bd225268430a4a8254f1db6d710304a38b0f5d32311e9f34ac25",
	"replica_failover_complete":  "1a686459b50fce64dc14e7651dbe8826b7e96dbc7488053adcd53e3c10555cc2",
	"replica_failover_planned":   "ff6e4bde2af8f1a4372cacdfb430f4c8074a97e58e9fd15dd57c583fcb8c6d96",
	"replica_failover_rollback":  "33813be07fa747a42ae71fc7728f0b92063ed14373ea81491f4abf9865e65d6a",
	"replica_failover_test":      "66d7eda471f7e009c096bb56e3e30c0d58171ea982821caf2257ceccfa24e88a",
	"replica_failover_unplanned": "a3895e7fc26bdf5e6d7375b3519d7984789e038f2e4082744e95c80ae8aa7e79",
	"replica_recovery_points":    "53267abf32553eef6da262fdd264ce18b1bd141c45b560596f31c00a63b22b0c",
	"replica_remove":             "eda43ffe47a6bccdcea84c786695f7e2bc3de4d6cceba04c0ff459ed1995eea0",
	"replica_resume":             "99728ae8d03aff87462ff2cdb4e341c1cd293f496fed9f6eb633e08fe4826958",
	"replica_resync":             "0fe645b99f5d78c009c016eec6d2b192ec3b8d0b3da3a844d9bcd1e91d1a7707",
	"replica_reverse":            "a2df5c8a69d8208433beaccbcfd5aad23e9ba48342796b48b50c3ee64c059a46",
	"replica_status":             "d2c0a8ebf2c6b74755ae39937b765adbb66a0064c14e3ec97f07af08d1b757ae",
	"replica_suspend":            "d4ebdead4a4afc60fc512598178b51bbae8ac383529e39e1ff7b2f8b8f8c44d9",
	"replica_unconfigure_host":   "1e1e391063dbf1969989fd710a7a6b7faf73642a51de5aba1d99e195e1aa5c37",
}
