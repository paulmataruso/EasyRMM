package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "4de3cbbf62f8f6e75d8ea62fe80fbd3ca636cf7c4c7a97ee36657b7b6f4eacd8",
	"checkpoint_create": "e8bfd9adec0a931ce1627a604782eadf9bdfd03cc1eaee021483b129354a79b1",
	"checkpoint_delete": "5f34c633117717817ff61c11203fbaf99ace1ea70fbf346f6472bbe826fb8f65",
	"checkpoint_list":   "3612b0de38683e4808650c69c492b3ce3c2bc90a3737d3240b16bda7b51d51aa",
	"checkpoint_rename": "afac5c110e0e290bbb2332a5ab93a87ad43cf68e4c6fe0d9233bc4078dd2a305",
}
