package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "a8ce07157df10063863c0ba96781a5b1cd35d9a0c96592f853b4bed88675950d",
	"checkpoint_create": "8704e9aef4d01e8b5d591e698ff050f39d8c4eda1c7aabcb65dacbfea6bea58c",
	"checkpoint_delete": "36c59b55c37694321aa2ffff2ae04e25349c2128a91b38f8de4f1586b0a2d8a0",
	"checkpoint_list":   "bddfa8d5a99a1b331664e28aca669e7476460c838ad3f187973b631fc5932cf0",
	"checkpoint_rename": "25a81795ad9c54fb266e0217b7042fecd31be464c7faaf5cb57d9ec9f30ba01e",
}
