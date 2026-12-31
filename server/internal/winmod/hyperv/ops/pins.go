package ops

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"hold_release":     "5f0abb7be7ba1c5bbc774ad022c028d85ba6450b1114a849fea749ac9039a823",
	"job_cancel":       "f667eb1e8de429ab3e00eb57b24803e6496c56f7ca6bee8e9bccd09e9c34c7c8",
	"leftovers_delete": "67570a4119d7293a0f0b7ca25d54a980afb5733d875278a19f2d7ace2f730d2d",
	"leftovers_list":   "66ecfcf35e3f0960744b52cf0a4a383204a6a597b92dfd01f7d717d37c820be6",
	"op_close":         "a78f366080efc7b7da9a63fcb6f7e259c0155cb3359554a20ed08fc94ef2a19c",
	"op_pair_end":      "c03480ff2340454c7c1a931529b1196ecf2721310e9890c0f56b613d26c6a2fc",
	"op_resume":        "0d35c46d70005f1e1d1e921755076a065aab6d69e12349b00583657da0ac08d3",
	"op_rollback":      "639c5a22f17289b12ef6185672a77078fc36cabb9fe5510e68ccc15c6aa328d6",
	"op_status":        "68a550ec51bb391a91412abf1f896d7633941ab2e1d40918c1845cf2747421e9",
	"runner_repair":    "eec887ab857ec8a159d87b36e2b23103954f69469ceebad6c74fce1c2e528c4e",
}
