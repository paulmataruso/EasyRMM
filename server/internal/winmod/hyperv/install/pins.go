package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "a700c96487a835fe6349af226aff7322ef1a36324ee82797b1b6c7472cd092b2",
	"vm_agent_install_start":   "b4641c8b55b521f0b22b344d8ffc3af57ac9ecd8c6264f498ebc3bb4db080d2c",
	"vm_agent_install_status":  "c78b7feddd19247fe7fda4822af4228a5daafdb3c6ee4649f68811e7526b1bb5",
	"vm_agent_preflight":       "13f18c0719ceb7eb814cb07e719d0763ac514d4c24b5ae7f1ecf1aa629a6cbc9",
	"vm_agent_probe":           "985a103b59abf6ddebb674e1cf9c37f6a2609c02e05c62b293887842b3c32c0f",
}
