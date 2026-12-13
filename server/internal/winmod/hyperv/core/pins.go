package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":           "afa4e83f48395af3edfd175a853e68c2cdf54feff7710ff5fef7f0071444a834",
	"host_enhanced_session": "6b9e127b3149647e3a999ca818eaa87bdec8cc1a3d97997890f0669be44a223d",
	"inventory":             "bfdff1f68bd5af0e260e0cabd1f7b6c8ea4fa529e76f97be1f9eaed0db925656",
	"status":                "52ca741dbf22db07e3b7e81df52cc8c103e59e69377d40885cc1694054cb9eee",
	"tasks":                 "79c3b147d351a8b9bdaca305e913e1cf006699b34a5bdf3be5c429ae14c894ed",
	"tools_install":         "84dc3275161ba84541632d30e18a87da85ac6494bc1b411970ac854b3f0a4749",
	"vm_get":                "a3bf2399b8269488e4207ad56f3e0f566941f82ee77c4e46fa739704614058e1",
	"vm_list":               "bddefdb4f3ba95d10de12c4e74eb5c673182a8d35645e4d4b63eb0ecd8536864",
}
