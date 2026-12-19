package install

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_agent_install_cleanup": "fb33928fe9ca674af300a351c93b096f2d146614ab95252ecb1683e1107cdef8",
	"vm_agent_install_start":   "a266d6a012320d21d195333b4de0b50861614c978eaf201ab64d286e2340f526",
	"vm_agent_install_status":  "b819e03ec15b84465172f5e95b272fde9bd0cfccad31dd8e6c09a460e26fff7a",
	"vm_agent_preflight":       "b1cfa59b35dcc313613ce35ac959b32b38c43de46e989eadaa9735ca689331e0",
	"vm_agent_probe":           "761528de1504b8136e3e8f6f2f29da649767ffe25478f889eea4ffb24001d05a",
}
