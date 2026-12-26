package guardian

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"guardian_export_public": "649ec29b0f911b447df08f0a633bd62192b69e030e2a3c2828ed46bbdaa2bbef",
	"guardian_import":        "7eec8dda1605858121ca458182b332d499c3775a2f3e2f024397b078bd153ed7",
	"guardian_receive":       "edc854b88840751dd986026136202692a78e68b750889ff8a9c059a88a7d53ef",
	"guardian_remove":        "7b9a07a09f9be31d3974e87c83f12797d2a63b1d09aa0902954c6acd2c052b92",
	"guardian_send":          "931b2fd13c547425f819c92d1a67692dccefab1544b733dabe622d326e84474f",
	"host_guardians":         "578c97240f0f23554c3d74d1f9f88c658db386898e7f53133464cc2198c51817",
	"vm_tpm_grant_host":      "6c904940ce185de78a6155fd63d153a422efd5cd38c842bcc42b9d2857461c3e",
	"vm_tpm_status":          "3773b5a118eddb6760b2ff07d76d3c05bb75d6dcb99ae67993c6048448accd22",
}
