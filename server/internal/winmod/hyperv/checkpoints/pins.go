package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "9944325b7eadcd78bf3a685c54ac7e099391d44e7b9af254c33bfefe3a02498a",
	"checkpoint_create": "36944548c7ede99572129f6ed5a7801b88c72a6de592e1b470e0ddf8df4346ae",
	"checkpoint_delete": "25c69de0f1857306d8c62f6ba530ecb3dee81aad0e648e36c20d9702549e2b1b",
	"checkpoint_list":   "4cfd14336dd59381560c219ebc22fd3278ee0d794134f6d6fadf5ce73f447be8",
	"checkpoint_rename": "408d860b9517dfbd9988b07748093ec8d4889a268bd87efdde388c07b7f4ba49",
}
