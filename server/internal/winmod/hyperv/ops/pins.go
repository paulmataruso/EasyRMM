package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "b964256cf13b894fd65777093c96190f2a45473302a720b7f40d7f3190972958",
	"job_cancel":       "f70c2b8e4dc21459eda121f712490c4e6868b2f315ef37fa01cd764b39f63362",
	"leftovers_delete": "d91a2ff912d1b8c1c046ddd2da7ada97998bc2dc31734c4eea71e4c8f95a15e4",
	"leftovers_list":   "950eea72fce9b57c7391b59a86792a0e90c7ba57cd833a1428c234d40424b15d",
	"op_close":         "d558c3c0faaa116f9af61d59ea76cd0ed4e3da360a5fa83e05268f0ccc823af1",
	"op_resume":        "e6fa073cd9598d0216ec7ab37e67b8362aa201ba80e561baca5428bfc9506d9a",
	"op_rollback":      "24fe23cc80f897dad33e1d41ff4d6b75f1df02d69d7ea7304c3c1359f4459281",
	"op_status":        "35bc4ce091fa8e8534a2b33292fcbb98cbfe290f7a7ac37017f75ba7533cf3e6",
	"runner_repair":    "35d419c89c5f3bbb8b1391454fc559a85d420c4ecae9eb0db5215fd04917bef1",
}
