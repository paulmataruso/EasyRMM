package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "d731b47b39c135c1bcef222c3c9e0be25247f66144e0f7183dd49280773d48f4",
	"vm_agent_install_start":   "8ad2003649f9147166b11dd37a6fc51837e02584d4d6263c8639561302ff982a",
	"vm_agent_install_status":  "0952a0829a842240ff2f1b02d0963abe5ade67caaa6a72226387ba23cd8cd5da",
	"vm_agent_preflight":       "d8d6e98c9b8e3876239b49b85e5b9806626cdb66322f3ffb47ee9f50243ac506",
	"vm_agent_probe":           "3c0018d30b5ceb76a5dbb653db14c626a808ba6a0cca7e2ac298671a6a244cc3",
}
