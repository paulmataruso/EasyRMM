package guardian

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"guardian_export_public": "326ff4730926d0a6320b9df09e752c31ab521dd5aa5fdccf40d35abaf98539d4",
	"guardian_import":        "0941631c65ceac1c7e320313ea8272de82e67af69e52b5357092dbce0e4b2b9f",
	"guardian_receive":       "cd51ea977b2b21592e635681ee054245ae5d46f6fc0171f51457513816dcef68",
	"guardian_remove":        "0e9e28aaa5c73f5ffbf6f55e4152f4d4b3416a154e5ce507542fdb0cfea5bcb8",
	"guardian_send":          "16bb705d6e834cf07d4720ffabadc68d76f76927c60af1f90a028c3e11729049",
	"host_guardians":         "7189b6c5651813524c1ebd9ba67fcb0065b7c8cf36eb4b89148b1072936791cd",
	"vm_tpm_grant_host":      "77ed4687a620da2f61fb3b347db1d55de731e0c765a1cc5ecde119d5c0c9e8f5",
	"vm_tpm_status":          "b734da07f5947cf56c178643087eb1bfffa2e49c1fb37b42badb4f8a0fd792ee",
}
