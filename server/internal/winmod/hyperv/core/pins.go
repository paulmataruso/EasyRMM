package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":   "e6578f77c420c60647d49679a123251ea1aef33852a96cd5fa77091706db8821",
	"inventory":     "3e20330ee14611d0da32ada467b93f0e6d25c52349ea5abdf37fa7120e4dd56c",
	"status":        "c9ad820f44ab4da562fc42341b6395edebfe01ae2466d0e4a2ebb2078ba45113",
	"tasks":         "b914af8f5ad3c7bf9327a8903029d59c6cf138e91a79fa519fdff642c100ebff",
	"tools_install": "3058d04538527f4d6f352cb007c7d6d11d407ab0f7539d49b34f5b8d9c93fa73",
	"vm_get":        "b7cb7cc173b231446e92f0742dfbca5e17df8d10399a85ae965652a620cd0eb0",
	"vm_list":       "65ca57e4db10d09f2ac7c0c5a8aba3decfa7089fc89b2518a45e51d8856bcf9b",
}
