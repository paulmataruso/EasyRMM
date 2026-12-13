package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "1fe178039093770c483ff4f50caf8f4b19f006012bb4354bc1f3796b1b3f2534",
	"vm_agent_install_start":   "8cc7706e9f83b73fc2cd7e59005adb7da8a3f9dd92618d92d3e93358a7494236",
	"vm_agent_install_status":  "4e5b8a176df4f0b0c0d62084b946b18167a02984e5e0030fbc9d595afc311027",
	"vm_agent_preflight":       "0d487e8b8799758d340cf33edb8116335198d2775f5330619ecc6377de0368fc",
	"vm_agent_probe":           "d4486ca167b8e55d69612fc95c9d6d2bf058d38c4f1cd6c447c61b166e92925a",
}
