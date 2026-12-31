package cluster

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"cluster_role_start":      "b7cb06cc79ee9630959a5b304c34041b422924c754f87f4b86eda45a82fe2608",
	"cluster_role_stop":       "c71cadec87491b060102ac36fed82c71bbd286fa09297623eade99f9315dfd0f",
	"cluster_role_turn_off":   "82aec64d1b093e1d521b31e21e254015c9822af8452408ac941e15a9367d1aef",
	"cluster_status":          "edeb3cf267c9520bc5358d6c42728c4c99c089cf203cdcf6d676e4de449fa032",
	"cluster_vm_move":         "2c95e1c3e0010714830dcdfdb47e97e5e0a21dd1add4c26c331bdeb3d458795c",
	"cluster_vm_move_storage": "b26c18d190f8a502c012f54a19cd1f202598813ac3b18298e5093788accd5ca4",
	"cluster_vm_receive":      "ff29ec4608daf6f48babc57a509ef44f1ce6acefd0416721e8f1f95766098d2b",
}
