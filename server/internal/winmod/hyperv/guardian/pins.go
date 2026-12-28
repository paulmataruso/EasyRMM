package guardian

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"guardian_export_public": "1d283160484c38151906b720ce9f3d003a3baf014609b42d23761d72f7344af1",
	"guardian_import":        "6cc50766399175a539b0925444da7dce3b74e17e31262565019b23b3ee0c4a0f",
	"guardian_receive":       "a50408292a6c76a073a12005a6b2c0fd954c37aa0035d57ad15ee7aeb7c65d55",
	"guardian_remove":        "de9ecf99a5ef7145c96588644b94073ab555293a97ad34174978651a8b9ce8dc",
	"guardian_send":          "f3356289875ee9625c491e5813bb90a71f04ab407ae9ca1a58a2144f6ceb0323",
	"host_guardians":         "2329d8c9200060874189d264b34f5cc0c144120229509e42a124470c318443b7",
	"vm_tpm_grant_host":      "96fcbcedfe52e4b17e28f0df016cc866151d1ca04a6af1bf5f9e5bf9c89d9832",
	"vm_tpm_status":          "8b792e68421562f4b8e2b777a65d6a476a2c99f6239766e83db3f95b7cbafbcf",
}
