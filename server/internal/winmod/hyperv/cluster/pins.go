package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_role_start":      "381659f74a68cc88390876cedcc1b394b8ea90385c5ea3fd79b890fe1ac1c9c7",
	"cluster_status":          "2241fb62f44cc043d2d26ef5f2287766b522f361a8a1791f2bdb5d012c5666b2",
	"cluster_vm_move":         "739479a6d521a9ff408b88ff27dcfc618b57baf201b3a8ddb4e8e6542c0f9cc7",
	"cluster_vm_move_storage": "a2a4a86f59bda4a4b3defffd752b44902e66df42ff909df6afcd0a839722609f",
	"cluster_vm_receive":      "e281f5180eaa219e8630893a79a33307fd0b82017e43e0b4f43b23ebf939ff36",
}
