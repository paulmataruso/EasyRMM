package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "b15034edb01b1924b1b992e03f8abe8b681089c6fcc1c626b202d58286683bcf",
	"checkpoint_create": "8367f47d34c480e412f56a59a8cbad39079e1ae63889523b86d36ebaeeadeb8b",
	"checkpoint_delete": "8b454457c3ec2cb58476d81137b1fd0b21eb82c43141a1dce17da018007123f3",
	"checkpoint_list":   "58adb7d9fd7de3f04f7e8626b07c38267b0300fd0e3d4184df6f19d2118fdcb7",
	"checkpoint_rename": "cfc1b9ba47c6df4174d79205c3898d1cd8b312c6df29858b9bf527a3d67e08d7",
}
