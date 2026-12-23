package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "798ffdea8fc88b4f1955591e3477a05782f7288c8c5c65d2326b222d40716a07",
	"vm_agent_install_start":   "02b9dc677fb1fd064d6eb7d019a7501b62be1beea3f5ab732d2ad4a1952e31dc",
	"vm_agent_install_status":  "85820164f8b698470ecedcceeeb53198b4c9db2f07730dd22bdcc60a4c655235",
	"vm_agent_preflight":       "16651b7bd8aea3534dc370b88af5a352f4c4cc3fdfeb4e15230427ba4fcada7f",
	"vm_agent_probe":           "431bde66cd77e66e293bce6df3b0c3ca7b62729b3f282887055508170208f962",
}
