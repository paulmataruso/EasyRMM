package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":   "b87e960afa95b8f269770e2851b4d87a5d115fac392cbfae2bc7380a07eeb0e1",
	"inventory":     "8d8e3fc8b7d21c018234002cc2693ba1fa8b4dfbf72a39bb7bedf7ed701b21fc",
	"status":        "782a533e1faaba2b063a9e3a15660613ce3c0c3a05f8ced8395f1ad189960231",
	"tasks":         "1cba6c26e5627d5ce571340ff877bc13d09785d71fbdf569c7e35c6577e95880",
	"tools_install": "0d109a72a1e0e7b5c9df076f1b0ef5b269f0df59421c69294f344f89b590b21f",
	"vm_get":        "91786aca527130205c1ed3008aecdbcb0b9361e071c643efde4b3663ee870bb1",
	"vm_list":       "3c00da1a6de0d9a871b05a8103cae0fd368fd997e79cc8a245eff461342ce728",
}
