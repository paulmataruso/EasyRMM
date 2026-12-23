package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":   "da562cc17db01861363d9cb85422b931535a2cfb289a3dfcaf2f073793b426de",
	"replica_enable":           "0ff431b6e5d8beb9babc3c10c8867794bc548217c3d73379de7526aa4cf26d11",
	"replica_failover_planned": "dfd000194ef9109ffcfed63ddfe68c58a9ad7be0302b0ce06b4cac195a69356d",
	"replica_failover_test":    "346773fcb2ccb54749118ea125648f06e3155dc5123600b4b5ca53780454164e",
	"replica_recovery_points":  "a08af6d4e0c71fc6687b817e440659731cafd0dfef844f0cee1137f0aacfbf25",
	"replica_remove":           "4cfb345ef131e90cf565c7c1085233664bc42843318a38d352dc03bd3684cceb",
	"replica_resume":           "d9de066dd8773dcc76a7de7e22b03072298a2cc5a302ad6541131591cc9dccc9",
	"replica_resync":           "a934adb7f5e765a6514ccb0d3f9adf16f66abc0321c74d535a587930c86cfef9",
	"replica_reverse":          "d4a9596ad2a28cabd7979f8ab86f298cf889c7b07b6e2e3a408a0335c3ca6446",
	"replica_status":           "91700cfcb5c7c2df194713ffce78dbc239d039e8b44f4b358ab2086df62f3804",
	"replica_suspend":          "42bcc471c75bc1c893d311ccfce5f2cfa3586c28c712310b2326998742f7252c",
}
