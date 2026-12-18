package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "cd6a2b10dee5f2a3a5c7bd5efcaa5cff81046e5af6f89d6eaf4dd09392384b7f",
	"checkpoint_create": "33f2d8b87b6242e7520f8090f0026d093e5b5f49baad8d57b30ba27ff03f24cf",
	"checkpoint_delete": "4fa7bec5adedec57faefbe2890085950e6298755c9374f081fa68ba863d23a49",
	"checkpoint_list":   "1d65cff09802c8adb760aa81b2da774e5f13e18c8e091d1da125af76ad311432",
	"checkpoint_rename": "7c2aac44aec257013cda866cde420a283011106fc1c27e99a8e60cda29c1f756",
}
