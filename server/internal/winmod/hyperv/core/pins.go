package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":   "9643dbd252a67708468c6b33589f55f9e02abcd088559e59b9a03f638bef76ab",
	"inventory":     "736905f20c2c288a00a776a0de1405a81ced2bafeafd69b64265c47e405517c7",
	"status":        "c9cb341c6ea64c43108f0866500410edca4bc4a522bb0f26b9abb86281560086",
	"tasks":         "2e74f748eb1d7b201cb76527fac0b571fc2f7ebf9a4d6c97b7954a75f96fcf0a",
	"tools_install": "513f166deaaea3ff0cd0f0ac05ef72472c9d5a132e91c8a1bf08bcbe2a7829a5",
	"vm_get":        "e8e1f8c9f0e3404849bf9ebfcb504a8a691894b41ce99db7f3f6ba25532e2617",
	"vm_list":       "7a53667797aa3140cf394aa5866d3a97fd608f925db0776e9dc150c76f787799",
}
