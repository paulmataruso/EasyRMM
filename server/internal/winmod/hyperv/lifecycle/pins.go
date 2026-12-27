package lifecycle

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vm_delete":          "79bcb66e8cacde001b7bd25ef0ab3403c8497ca7ff975d96d942aeb2392955f0",
	"vm_pause":           "2de1d4cd4ef7f3c6d1ee7d0a5bc8afef6e57a022adf624fd24643b56d082bf8f",
	"vm_remove_old_copy": "5b6bb1704b0ca689fea445e4e2e5a9f227d8935820004fa6c96a9c4fa12f1fb6",
	"vm_reset":           "0901dc0bfce9cb91b4bfe18d3742bc2c9b638dbe7a652753a7f6e015f0221ed4",
	"vm_restart":         "da4681e64bc65b87711f84b9e2c8ef272a1a383afe67b0e8d42305dcf6938a29",
	"vm_resume":          "171597792938482a0c760d5fe311f70832e15ba8a783fc55fbc14dea2cefe4f0",
	"vm_save":            "723048813c57cdb61c6e1be18091f810973a0043671c966303709b6aca4305df",
	"vm_shutdown":        "5755d3c6ec8b44025476fab630b77765382160d90d852c1c56cce7d3aa4c0890",
	"vm_start":           "3257857d1e1d62a64b4485f9e5bdf21a3f1c439f466f068673ecbc9c0ec841a3",
	"vm_turn_off":        "e2ec826ebf29581e78a4be2b8b0738264312edd52f96a0cf35642d283843362e",
}
