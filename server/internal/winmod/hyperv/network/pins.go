package network

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"switch_create": "ab5dd3cb803a7968e4b3f0ef6c320733f6706c765cf5a1c43d9cb7b103db4aeb",
	"switch_list":   "a9b2a15f593104a03278075312da0d6f09262a2f61020fd9b9aec7574770ed72",
	"switch_remove": "912a66258a6eaf774a03c5623d23075038a1d0ff189cd98f47195d43655974dd",
	"switch_set":    "c8acfcff09075a2ec24bde6dd2cda6155168506a03aa91fae6092b0aa09c002b",
	"vm_nic_add":    "04da66342f2c9183502c9bb2967eb827d51ee74df0bda80c5e88050041a2005c",
	"vm_nic_remove": "ea3b9ea85022682105570035d0c797163bade7be4cc36f3cc09ff34a2f5ac83a",
	"vm_nic_set":    "6b801da576ed4880813098451e5cc11fcb1f1b8fe390e412bea2e1bc89137054",
}
