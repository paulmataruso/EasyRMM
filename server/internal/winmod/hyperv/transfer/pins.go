package transfer

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_export":  "3339d62c78c31c78873fd89ab26d26ef03a614de6ce617da8608a0cdf6ba2821",
	"import_check":       "3da48a895449b461ebb4cd8f49e64533508ee77ac1c76194c8003415aac65fa5",
	"import_share_check": "4523a1001a40f12129bba8c94ba8cc0520482e91d558c5a3e21a3d652091be8a",
	"iso_attach":         "1cef6d19b79bb171ea51a35c87c663532a832fb96a5b58e45e6bdbe9069c50c7",
	"iso_delete":         "69464ca8a3094a140ceeea372ae5443b34d9d0496024ef3a08103fa084ac29a8",
	"iso_eject":          "d3e4906337c149eeea682f2187c2b1597a047f8d5f47f2d17d00f87ee6584846",
	"iso_fetch":          "57917a3e239d8720b5b3c07244b9263a8785ed9b674042774d05cd2cb3a5d46f",
	"iso_list":           "d6098601a74965e645e8557738a450fe55ed783fbf7d5bca074eb459431e796a",
	"vhd_move":           "e08ad660b877e4d60874d90411b10223dfd10e3fab2695270b6af1310715a5e5",
	"vm_export":          "1ef7c89ef0f8a0a614dfe59e2136eaa7d9ee995a1166ade3e723a9ae13ccbf52",
	"vm_export_share":    "92d670f7cdb7e36b2ac29896524a7c4b88afe04d75b8cba0763b136a9549490a",
	"vm_import":          "edb99fe8a00e52b488ebee65bbb320e93bfac5bdb7c3403f0a5fc2e417281905",
	"vm_move_storage":    "4996dcb8bf7711966bb410353a70f6e7734afb0bfdc33c5273dfee02b93f30ca",
}
