package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":   "545c3b4294bf01d52da9d8ec4474b144acaa99b3deae52c88e8bcb36d3f233fa",
	"vm_pause":    "8f0861e64f4174d44b0de56577d8b7c0cbd8b04cf6b23c76a7c3cc9bdf36121c",
	"vm_reset":    "eb1ec8feba0cd55d753c1fad06a82c5bf32c77592331ebabc9313cc2b56a9e26",
	"vm_restart":  "f3e0dbb5619ead5e8fc77938ee67e57369e74b3849ab3bb91d61d4ba1833de11",
	"vm_resume":   "495d2983b9fa9ed390e76e2a3f3c5f65207a234d14296dde336fc83f2ad400d6",
	"vm_save":     "6b892a3de46c11f7dc59f2e7460f54afdb7bc34743bb3386fb1124de6bab7f9d",
	"vm_shutdown": "62e451514437c0a20e772e3eabae541164012007f9b2509d891b1011cb12c371",
	"vm_start":    "081c57bd9b3943d934a1036e6eeee2eb96f62153b838999f09b0caff0bb94b1a",
	"vm_turn_off": "2c29a9c180592fa9abbbb39360fea12770c4f522f0d90ae832b700890398ae64",
}
