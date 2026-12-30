package host

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"health":          "fa3b086b15034be512c5a3a1505f575194800797c216bfb062c7a6ee549cff23",
	"host_set":        "1a2afa53a0f4725b8e19f50fe92f19fd555441f58990060ef9c8a6097af07ce2",
	"service_restart": "a92a104875a2b079d7326222458c6f7ab1fd0a848105af3e77fda6e0d57942dc",
}
