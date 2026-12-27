package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":          "dd876c89942a7e2e6ee0bd47c55470d8fbc9e76409853de35faf729cbdd8edb0",
	"vm_pause":           "e61535024c3f27d42734c5b4ddef1c886604f680e425f40b98c80f7a1f229683",
	"vm_remove_old_copy": "c3c4884abda1a09b2bd7aa3b226bc3cedea2aa00f7de96d43c7bd29c5c67a432",
	"vm_reset":           "a7b0585aadf09f7a1757edc6d6a7817ef81ae36bf674b21f54bea262605e6784",
	"vm_restart":         "2926f501cc0f92b8217909d47e654e27be8c214a937abe2b49ce6da713f49a9e",
	"vm_resume":          "1082bb73a7a571663aa074656ad258d6fdf897e7d8c9cea790e9b57211f79a79",
	"vm_save":            "aa2fb9d0502f9b73475926b097f28cf70a69e255b4e6205e371255f8ddeb9c3a",
	"vm_shutdown":        "c396bd3b58ac879e79c26770b1e92464a3f0695d6e7b0576d573e4da54e4dbef",
	"vm_start":           "9d6a1a68707a02c5fb8874ee49781b4f6f736229d107273cea4231036818be73",
	"vm_turn_off":        "01cec3699b1d7e1eebfa1dcfcfbc4155d821536e4913f9753952bdd46e81f63b",
}
