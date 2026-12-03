package grouppolicy

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"gpo_backup":        "e197017c94a0f94318753d34971b9f9cc8b074f5827e1cf4bc6dda906c0b2b4a",
	"gpo_copy":          "05ccbe66f2ce3da44e6a481261770c8c646e61bb142a539c203d036a9682a025",
	"gpo_create":        "6479cb2aede3f4a94681d51847bfe90dfc3bebf13060f58f37903426fc0eb1c3",
	"gpo_delete":        "40f9ce40ff99ae6a96dfb32892e7d26f793697d55c933f83befe653a0b395ddb",
	"gpo_get":           "463bb0a8117626f983e8ff311b756c74ba7921829b73b803d9124dfa5f5dee0c",
	"gpo_list":          "69e4f80c2779e7da80b53340a4aba181c5d9cc312656a27246388eebe389bbfa",
	"gpo_rename":        "66e874eede18ecef6e64ab496c46171651f1958a5f37877664c6de03a079c422",
	"gpo_report":        "db681b17919a67c28a7d891dc614d5dbff9fc72b24319a7707768c9f02e1db6b",
	"gpo_restore":       "16759ee46df33733fb4766e5e9d5ea2755dcfe6d28c74285f3dab005793e797c",
	"gpo_restore_stage": "c87524080f264ca20e921cdd72004ff846b64f4567c77aca09c9e8c1a7b2786a",
	"gpo_status":        "02cddb4ff7957585b7319319c523c60279c53450536ae7b3b9a22fe31673e531",
	"inheritance_block": "18e563c73131a49cb6ade0bb338d6ac22a1ef94e6031d2c6a2113094ea6f5bc2",
	"link_add":          "464a4166e5a50514e8640e211b564f9a924690735c318f31e12041b1f679c45e",
	"link_enabled":      "149f7098f9405525bac749afdd6b75d1452fde658d540e5ae588c26e1350f099",
	"link_enforced":     "a2b4a035a8d31c2574b965d632f7b90cdd8ac968f10232f915c5073d4e819e4d",
	"link_order":        "494b093dffd5fe96ad374c9f3a7e0965ef72c63e55a08ce4d9e067e66cca5fed",
	"link_remove":       "4dd2be805df728cf7a41699766f6375a0ec68ec825d4312be5503751d76451ca",
	"link_tree":         "75bcf8c09de2c25b5be816dcd3e4827287ef1c8231aa0f85ee5f99540409da9d",
	"pref_remove":       "f84c1c59b00f7d995f3c29627fe819eaa93c7bc3323ab9a6961fb637b1108f61",
	"pref_set":          "2608394753d8948b4433536617909bc1813e65dad5a5d55b44af19b6602b26ee",
	"reg_list":          "98983eae321d2fcdd3ad95289cf5dd9f71bacd79a11afa18d117945b8c562d52",
	"reg_remove":        "9db77151a417f6962eb17a17dffc39973810bdb22f62151e7f4e37a50c5f2d83",
	"reg_set":           "585c4708e41cf42dc2ee1b8f1dc0b94a85b6c12e97e70e923d2ffe633d5ab48d",
	"sec_filter_add":    "27880183307f1874f6a19ee779567ad888ce1c80aca1ccdb48c32a6bd67c972e",
	"sec_filter_remove": "4963e5dd66bc5734b8e01a56a663d99c1bd4f2707c4552e83b949c8e565661f2",
	"status":            "cc9c09444ad6543340881e3a056fecea7c89dd883df511cbc7ca350d5e3d5330",
	"wmi_filters":       "4126b8d13b9b2c89839e710ff09a79bb3a37804609afca2667d9b8bf22ff21ab",
	"wmi_set":           "a964f46f5f6d8729f6f9b074122c39698be4dc12e05a3d1a87a4996d3a8ab8cd",
}

func pin(name string) string { return pins[name] }
