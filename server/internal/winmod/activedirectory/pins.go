package activedirectory

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"computer_disable":    "798fcca7486e1661ee6bbdf719d2a9517b49d8d7e518631a1e8e2ff9782868b6",
	"computer_list":       "787bb5995f95e9f846960c6a69179f400d853f2b02b475e6b1ba58f3a891302f",
	"fsmo_move":           "1af8d102b105078c0dbff24f31356de71f4759979717f36572266acc15b32faa",
	"fsmo_read":           "4ee261a9e0c4cf665cd635053a5553af76ff897409f19d2436c29682d989c007",
	"group_add_member":    "85437965f35d32d33c11bd81d09d708f353e88643bc596c2cd0fae98ed1be44a",
	"group_create":        "2a49877e1cf39a13a95ec057f6af0b0c477c16d88675fdc5a72c8a9aa561c5bc",
	"group_delete":        "9b128701db0677c7782e1f893c649436136985adce9f5601c8f5a5fd426ea096",
	"group_list":          "d9a412279968899042649c17851419a3095081f4201a3ef8c2033f72e3730bb3",
	"group_members":       "5b3d7a9bf92da6186e95561f05ed950859bdbc0a48f9e1defd97cb0562c0baa2",
	"group_remove_member": "702230ea00187873c5ad4adc44abab232776d7320d01fe1c736c05225803290e",
	"health_read":         "8a462e8934a3e7f4ff5ccc75a52ac001e6019466a2b5244bcb81c84be3b22e6f",
	"ou_tree":             "19b3a303a3aa1f5abf20a48b5ac46286c797bdedc589fc7e90360c86b207b113",
	"privileged_members":  "554f57643ea6d2918ff22fb7fa9f8c5af1ecdbb72e42bdb9d21e4554784ab1a1",
	"status":              "f9da7395e89b89d8aa286ed2a01364d790e44b3a5009e557c5d0676267611821",
	"user_create":         "985238e2af3ffd0e9217aefb0e19315316c12422aa62e4025be56067ae14f6a4",
	"user_delete":         "8d905f782445d2183173bd67742d002f8d6af169a69de06889cdb2d8b46d55ff",
	"user_disable":        "feef8e9cde7098da2395d57733a903e30a4a855dace76d3a4c417dce745c2fc9",
	"user_enable":         "217bcefaae046f586dcbe291274946743a635dcfb25c0a7c29abf7132a85cce8",
	"user_get":            "f272b48f2582f969baed5433caef20acfbd53af7349caf929cdc0b94d8059820",
	"user_list":           "6b825e2c335e1f3048a927aab2eb7540d13fabdaaa191a95010e3ba2df242d83",
	"user_move":           "50653c13a2f01f55a33a1d26b825ce7d278819408a7863febc0f60e58905c13c",
	"user_reset":          "6d2347e1c8a09f51fa17b7e9e660d2dcf6bfb995940efea50e58e43698a4ff80",
	"user_set":            "bc70308e428b86f2e8645087793881f9038b86af42774e9d89337e71aa49f7ca",
	"user_unlock":         "be66e9bef3e8d1a7b68dd184c158cf5f06a88467754ec0dc08a92a8381987917",
}

func pin(name string) string { return pins[name] }
