package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":   "b706f5d2e86149f8eaabf7c0a7cbf2a269f9086e70c149e154c994455dfa3c47",
	"inventory":     "64c08765c5a48959b791f93532ce55d64275488194a41bd89c7ab7536cf117d8",
	"status":        "f13169d733da9ee4892ee30dd85fdb25cdc1ce96d78339f0ce8522d3074b27ef",
	"tasks":         "bfc168942e605bc46f3d0cffc1c8565bcc3dce49dea2a6668512a464ec1f10d0",
	"tools_install": "344740e57cc856d4ef93798169384dc88c463373dffd8d37d77fe2055037a1d7",
	"vm_get":        "33c2bf5f98e12dca1eb3a03a78da0a6732acb2d47ff62138a81b47ad29b9474c",
	"vm_list":       "099e10a1d2edca1d21791be52e0f6a889063373805cb3099f9f94e4a3e9327a4",
}
