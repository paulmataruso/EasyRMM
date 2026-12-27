package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create":          "6b08810632d6935ff3e17093a2628d553478416781a930d67b578f8c09d3899a",
	"switch_external_create": "de827061c7ea830dafed55711d8c9333b6f967c90ac0cbdb73dabfc7880e9364",
	"switch_external_remove": "7d822a99629d5cef87daf8a17f3f21b9e0ef162482e616770cb56b508667bb3b",
	"switch_external_set":    "58501d497e87e7f1e5c51b7863d81aace8a1f37553381690b6a1aa30fc46bbf2",
	"switch_list":            "7171a3ed58c8124bc0c1057d5450caf3de5a2a315922c683fe4224bdd1a3aaf2",
	"switch_remove":          "c8520327334364367522fa08dedf576a84cf4ece8c9a82c16dc6b652831f7795",
	"switch_set":             "b1091fa2329cb53bc90965721a6dd6f77e5c7bd63c6fb34e08a252a33dc91e2f",
	"vm_nic_add":             "577ef7c6554eca4c431a73f3062f5d308aca7618316ace32ce76e11e79be5b96",
	"vm_nic_remove":          "22b1401662a27ea0a67028b4be82e43275fdcf75fdbbe7e5efbfaa0e68ec9225",
	"vm_nic_set":             "2df6483805a3f74312b5b7b0222dcaa1867ccb4628d9611ce248a39d1befa43d",
}
