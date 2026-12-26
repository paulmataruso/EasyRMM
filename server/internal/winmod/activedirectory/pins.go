package activedirectory

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"account_check":       "d57f61f8268ed21430544ca7a5ea5e6d5f22f2a807f1f7d95f86a200e31178dc",
	"computer_disable":    "fec710f997b734fec0543c3d173f5c60f391de52cff45c413fae96c441c8114b",
	"computer_list":       "aafa134c27ca4042a45d9d087e1a21147d1b07b8cb7939cbb543cf12170e38f7",
	"group_add_member":    "3e236a3b611d0fc41488b291b20128f9bea69c3bdf83b48fb0c7f90a3ea83fee",
	"group_create":        "b8d487c711504d3c52d063c2e9cbd16415c0086d77b564443fea477f29940df2",
	"group_delete":        "6de3164dc240c13d3e7ccf3be23b856edfbe8c61c6dcf4499649e0b207804c80",
	"group_list":          "61d2ef92b529636ca06062e184fb6a2a5f042fe7133ff709f3e27993ab3acc7b",
	"group_members":       "bee168a16c547d4ff08061f951f9f66f188f5608a4a23a5018cbbeb626603b04",
	"group_remove_member": "6a2a1111d71f00addd9e29f9f492e6258ce747957239e28a12cafb6d24b7bf8c",
	"health_read":         "7753bf3fd425f4cad424ca5d2f8584f03bf41afba2aad1045f6572bbff7e961e",
	"ou_create":           "210ff8d533896be9ba9728d6cb7f40a763e0a3af0ba832d6f4c034071dc4a60e",
	"ou_delete":           "6eb6328649f93297f8b42392fe49ce9c9e42d7fdade40dbd2b7a0dafd2c74271",
	"ou_get":              "3d8d6faec07af894e0058f5767ff103c756b38bd3f2fd85e8f30a835b22a9842",
	"ou_move":             "b176cf1f8853d6d8ac80f418b1ca4a2fea7d5b50d6face1b1cfb42543c8a86e5",
	"ou_rename":           "983bd10ec0239b4c88780be25a670da35a12473ce153e9f1c400884c86e62ff2",
	"ou_set":              "b0fb810ae340693ec3a509056329414e4574a2112fd27343c591b35d6595d520",
	"ou_tree":             "6b66e35739237041d46d8a2f2354f0f65ba8744491e1a059e817507e641f43d7",
	"privileged_members":  "402af6b110af76887dc64c20b1f81c2a279eda779df774944591fd5782edb9b0",
	"recyclebin_enable":   "2fa9e143d67538d95d5be105a3d9b221b06f3b3dc94def4895596e93dc75c61b",
	"recyclebin_list":     "45d3369a5ac5e9b2387875670eb72f4a69f48e0b4bce51a01bc06bbddb6a5678",
	"recyclebin_restore":  "abcb1e12113d45416399bf6a241541370fab3bc9dd8abba74d9a31523f7c12d5",
	"status":              "08c59d243ae91701ed066a0a97da4e30529791f9d8a3831eaadf8724c7157444",
	"user_create":         "7ad15444eef96a6a84188b0af59abf346513f6ceaac6b4cd19611da07809bc83",
	"user_delete":         "5268497af126acd8b48b21c0637f61a5c291a07b3ad66f2e48167b8a34ccf341",
	"user_disable":        "7223ab8afee1a13911702ca6108769cc17733df7a483e52ca8634f045da8dba1",
	"user_enable":         "06e44a80f7eb2e4e8b35e2f9e5fd3b210b8b23c6b2f61fe615ad8e851c9deed6",
	"user_get":            "29bc625a030d9e6a6e618ecda812e630836a8a0cc9de18130f6bbbbd39cc7aeb",
	"user_list":           "11d6afb9afcdfdabdc7a3e6f80f8b3cece073e3c29fccb8d58ac604c368cc637",
	"user_move":           "a747298fbc52b853c20642708b07e4d2a8ad37dd924ab497e48bfa2fadd288e0",
	"user_reset":          "fd1ce7d56cd40980d4c81605f3571b649ac2b822822643f0d72417787e2e6eec",
	"user_set":            "07ac0a4367b9c8e5a1cbdd4a1fa13921e1d7300d841e1434887ae7a2104ef1b8",
	"user_unlock":         "6af0d8c7aeaae6713a4403299338a5e0def9892065b402088e87b857a792ac43",
}

func pin(name string) string { return pins[name] }
