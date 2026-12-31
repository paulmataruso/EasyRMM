package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "e9541d2da3b4c4ae562111d897918b88751f37a432ea34e9926de39dc66f62b8",
	"vm_agent_install_start":   "1c889bb6937cc8e2c4a2e739a532922d16ebd52119859eea8563ca3a1a72c6ab",
	"vm_agent_install_status":  "305ffb6ad557d455c847285c6ba9facf75378b34e70420098b96f466ae523522",
	"vm_agent_preflight":       "960a086d9728c09a5df59875ed9ca63cc392bc5217f35e6914c2af68889a3940",
	"vm_agent_probe":           "f291329173d2dddca78e4792f3317f2e35e8a7059200842fcbda856f94e777d6",
}
