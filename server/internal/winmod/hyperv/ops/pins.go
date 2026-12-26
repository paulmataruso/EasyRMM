package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "94ac1a8d854d110d8916139bc15423e01e6f3ce531a3a015562672db3ef5fb2f",
	"job_cancel":       "0b86498f43ea3fbb01764f4181e53b3785b6bbfdb34df6d1870e6b135100cd25",
	"leftovers_delete": "aa0436b9668e469c8b14aac160e131fa8f4548cfa96e842df64d9f29125930da",
	"leftovers_list":   "08be11ea34756f96d13fac3f6d63ef1d9c7a6090915adbdf10e5e415573c3d35",
	"op_close":         "85f93ffc5e10ee6a1893c3cf8709a4026ac3a7bbfbd66f9688f57c880f264cfc",
	"op_pair_end":      "1dd02d8bdea173fe9d3863cb93f7aea64c302abb634c4358fd0c50f9b5bf7f9f",
	"op_resume":        "890bb6505d59d54268560d8058167dcc7e4fe74605c30b1875204a5687a61fc5",
	"op_rollback":      "fed1431c02869455904c7981067c950299e9d5caf6f49d03132c9725659db8fa",
	"op_status":        "ffe146506a789df201d7fb87d56036b70fe9ff8ea8df7bd030b0206e24e7bde4",
	"runner_repair":    "59c2ba3e5ca2659cae0a530e7c7cbd09776d39e5050dd6835af59ae3adb4d1f1",
}
