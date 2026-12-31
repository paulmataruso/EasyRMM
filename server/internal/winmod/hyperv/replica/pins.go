package replica

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"replica_configure_host":     "297ed35810bfc5c5cfd8eded029745c034fbb5526ae35052ec10448009d08f97",
	"replica_enable":             "e2706a76850bbdd7ae55510d4d23403fe287329caba99bf16afa820f870529b1",
	"replica_failover_complete":  "c68d6504c3fea12d852b2910cf2e0b1d3425702443571b1ba36f9d270903a7a5",
	"replica_failover_planned":   "594820edaf520f9c31396f5c2d1fda02b2c165658c0bae4524d385fbae0744f5",
	"replica_failover_rollback":  "34bdc2109929debc369a70b1c16243059ad9edb3bf22d40d94e8c02723e39879",
	"replica_failover_test":      "086c9c7a0527c82d5117c4592584801b6c988a7d25a5f7644ff9e3255bc02b8a",
	"replica_failover_unplanned": "d2adbcf0ff90fcfef122c7a32a05cc396eae03173cc4db5cb1096523172d1ecf",
	"replica_recovery_points":    "76efe60304ee9969c7fc2966c178cadbeeceb5c1e21d76a19de6211ed914aff7",
	"replica_remove":             "be36f3dc9903afb95c669a065e7ae6e28a6ebad02d1b7d2fc0edb112cff75efc",
	"replica_resume":             "0688edb60247e7d9ecc8702aa4361d927b3f70d5ba52de8e39e60a54cb936584",
	"replica_resync":             "d2be023f00724182ee72bb0ca3b930e6569ec06c8da865e93e7a70eda9863a8a",
	"replica_reverse":            "cee880a1808790c7e136c409075721f3bb2aa5a809b897d80bd84e22e0758b71",
	"replica_status":             "4e0064caf01d47fe37e2f84f2f4777e874b7773c0f03edfedc715ba199c5f8cb",
	"replica_suspend":            "e8af08147abe697fd37bdc02b07b875d38e3017a8a7f2c94de9df59a89605284",
	"replica_unconfigure_host":   "9d9aa892938f31104a709a5697bc554169269f29fb8a926749453abc9a1bef91",
}
