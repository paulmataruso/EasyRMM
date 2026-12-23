package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "c63289c46764fc9f9422004fc455ab6f1dd076927ca94e11e5349a43ee0e4788",
	"vhd_convert":    "a56f8059ed5703f8ec6278086a7fbf4669c25b1cb85d64b3ff4df1f3b093ec42",
	"vhd_copy":       "de54d142ed3299d2c98a38844ba37b1e00d846cb3b8574d8061efaf935d0afcf",
	"vhd_create":     "042c56b89f42525a35c1c99c175314dcdb40ead172723ab85f8338fe48ac0247",
	"vhd_delete":     "6b8bc3980d885dbffd36c52a875bed49c3f97f16b52749814a8ca1c6d6b8c26c",
	"vhd_expand":     "f94e5db8a0cfc5b8d88c5ab70725fea4d9321debe2c421c6c5116d3ad86d8890",
	"vhd_get":        "45e777f538f71fe2f61476b4e2a3c1c4cdf162f4c79f6755d4195901e62534a7",
	"vhd_list":       "e4f6bec51ba92bb047bae05ea598dbc11965bb7f2174e365dbcb6f7426ff649b",
	"vhd_merge":      "13e8f68550f0abb79d91b85120f20650a5d81a0c983f5b55f5225f1b714636f7",
	"vhd_shrink":     "c41c28650a3aa3f10c5726e64faf162e04d076f04027d3243846375e7b347e39",
	"vm_disk_attach": "0b0b91f004a71ec71cd12dffcaedb0a1d0e2505398f0d5f4c6515412bcb09280",
	"vm_disk_detach": "a18709e652d65a03dc96a65991d4dc9f41909a50ea10278bc4ca4591c6ee7589",
	"vm_dvd_set":     "509ea196eb9417c5eb8ca4cdb9b86b237b0d0d6cef6faf8e27438dcbd8a6cbe4",
}
