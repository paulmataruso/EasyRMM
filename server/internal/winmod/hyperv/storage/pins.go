package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "974bc60a30b648c1e4db23207daa2d3cccc0a5b65fcc7402d0514ec25590fd96",
	"vhd_convert":    "56bd5f0c61b9f850b9a57954579fc6f13a1e5ad309d390fa9986fc8e8e9f48be",
	"vhd_copy":       "790bc19d49203b0717405f402af0b9b5159a9d65f189162a6ea92fe8830d598a",
	"vhd_create":     "80bfdcc0cd11e2e38132372256b6e9f575f81f5126b3f3260abce50a3ed2d75d",
	"vhd_delete":     "ab280aec835f5d2fdd0d052adadc506c282a51a33e39cfa7705b89d84417606c",
	"vhd_expand":     "946b046fab5242ad77b34e6e3878dbe37a16821b3bae33b99772c80aa4ba4777",
	"vhd_get":        "d6fe7e986b9205e05888e644f034bf8653b0af7a060bea4e830a03d9e787520c",
	"vhd_list":       "9b48587c6ef60eb8e8ebe3e0953dbfa5bd45dad90efcbc21e94c38e9cfd99973",
	"vhd_merge":      "e7347b151da088e53569c249c83508534a7012e792f29ba043baf9781f734e7d",
	"vhd_shrink":     "8aeffc8aca0fc14f19b557e1a428f8118d4390bdc5e7db228363938d221e4696",
	"vm_disk_attach": "6107a2707065e58e3ba21f7c6cdf49ea60bf3f95d4553112d1b90099ea5d21ca",
	"vm_disk_detach": "0340072e88a36d34b9d0e68b116e2ec5812bd5abe51554a7d706404d7ae06602",
	"vm_dvd_set":     "e81c35c925d52bc5dc66892c1d298dc780e8cfdb87031781874642e08a539a1c",
}
