package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "25e9265e0fa87fbfba5ef1b95e581be73839e0c71ff30b08588b0784ccacdf84",
	"job_cancel":       "bbf30f33cf76cc462d83363b69bec8a17be5a5049fb8329e3e29522011422469",
	"leftovers_delete": "dd121f323c0089d9ed18cf98176dda74ebc9bb321219e8629008b07c124434d0",
	"leftovers_list":   "489d59571cbeb8a7f81494d365a659bd254f5dcf96bc1516319fecc1366d73b3",
	"op_close":         "f81135bbead674ab064c4cb6503311b3586ef881feff278535299bf51319e02a",
	"op_pair_end":      "7ae838a5340a3214ee7dd0c8a7e464153a031f8647a54639fef7c78dd81e830b",
	"op_resume":        "6910dabc8ff67775f87d18ca326d34a8c5583cf254d5d0b969d3843d7dac3e31",
	"op_rollback":      "ba528da2e6655e4ea76ed3e5744cbe0505bbd9409e8984b59f26015db97fd78d",
	"op_status":        "00d16260507e85ddd5c21c0cac41c0804e0c7e6bfe50e056b218144bd0a99af6",
	"runner_repair":    "8afe29a92b38d440f77e91c626cd5bc77d87823d2290c95c287da52853ec6a99",
}
