package core

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"host_browse":   "02de5ae250957e7f458c81c2b6426c7491d38d7bc4272e3d8ca2082c59d8b766",
	"inventory":     "febfca3a49f2b94fa924585ca433d4528132af09a306edbdaaf29a5e745599f2",
	"status":        "58df18397f700a55e7fa09ea84e6b4c71739d3fbbdd914c7297825de6818bb2d",
	"tasks":         "19a7d839b3f705015f6f4675e9ca1f3134c5d9ced76fc9a2a76abf3d4d0a2b5a",
	"tools_install": "7db43615ab4023b1cd5287aa7ccaecb885e40f74db9b603d28a3a13ad2f73cd7",
	"vm_get":        "a34622ba6aeb7692407a8c9968f3453d0241eb0fd59c53d29040566673490a4c",
	"vm_list":       "7308c353f8d1fcbca9cc9c3cf3ed04fa2e9a2e8f147771ed01cbcbbc728f2bec",
}
