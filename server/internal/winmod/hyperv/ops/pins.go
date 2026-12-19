package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "3c7c431a7603f3e704985b4a8cb6be7b9e3ce30359271f171d5f0b7808836f4c",
	"job_cancel":       "3d8c301e0fb55ffc1315f415f7b1b942e76ad95229216d954562d4dac136265b",
	"leftovers_delete": "83220c77acb7bc11ca6b081346632967a4329a0c781d951f1dd1f18e6efb3b2a",
	"leftovers_list":   "1fdce2d416c2a9d26bb392ea9e1f0301a6678aa2bd80b52cc73e6a4e2430ab1e",
	"op_close":         "f8448a943dc69a114efe2dbfa38f49db1954b44bb6b98e787070854660270fac",
	"op_resume":        "86206829d15b8b2c9795984129014b17124d155e315013a13f834be319ce248b",
	"op_rollback":      "53b97789a162883bf0f7860e9f12b38ebd17e2e957ec149b9cb0321cc0f5e6b1",
	"op_status":        "66c1249e722f92efe192dba68b29c1f82b31a6ee6de9bc8b7c36841ed5bd670e",
	"runner_repair":    "3a00d36e434fb340ddf450ff511e47c007336b8ce6de69dd7381a9c00588bf18",
}
