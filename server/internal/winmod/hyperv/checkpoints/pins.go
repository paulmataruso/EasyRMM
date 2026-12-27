package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "d684adf3109ae3a5effcc2d17aeb917d709c699744ea5fc63e83efe8b81b6bed",
	"checkpoint_create": "ff7872d5cbb744c7411076b7b18dbd3872df1b519853833a83bd0acccdc853c9",
	"checkpoint_delete": "f184472eda1a32d40ff1fdb5e268dd00bb7fea7f8b77af1d3212ec3d9fe00d15",
	"checkpoint_list":   "bddfa8d5a99a1b331664e28aca669e7476460c838ad3f187973b631fc5932cf0",
	"checkpoint_rename": "25a81795ad9c54fb266e0217b7042fecd31be464c7faaf5cb57d9ec9f30ba01e",
}
