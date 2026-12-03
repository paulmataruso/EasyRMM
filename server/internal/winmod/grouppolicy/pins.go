package grouppolicy

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"admx_fetch":        "03c91f13d977ee87d3d311be27ea5c772912e12e3dc1b181b3b25d4c058764b3",
	"admx_manifest":     "e0de994a89977eb76c326d57a8f65f9eb534c2bc5983fc2174b37d06c56968bb",
	"gpo_affected":      "bc68c34f368dc428640512119b5a6ec5182fa546514f184d2b8183017995050c",
	"gpo_backup":        "2e08b9288fafa1ebfcced68df6f211ddf32cd624d7453f0e1415b97a2237696b",
	"gpo_copy":          "f262bdad5b2297c28ae7e855a93c1cb30aa096064b0abe497abac3c73816c1e0",
	"gpo_create":        "cc759458e8cdf828082e86b81ebf279461fe64ddb1ae0a553985bface79e30bb",
	"gpo_delete":        "3d9fdbc53f3d0754d85676e50493edacc7caf8bd39f2cb73205af8f3ca7fd277",
	"gpo_get":           "4e884ac6a7e73e9f990c0a1ab7d52b2580718852fb522ab92888e4d1b8bdad30",
	"gpo_list":          "b2c5645571e357da2b9b1841e5d3e95a91b122361e95361beacd89c53311b0e0",
	"gpo_rename":        "5f5d223e9f29d8108c4ea62e507d063614825cc702e4dd050b4805c138afcec4",
	"gpo_report":        "cb320882106515e995b084c7c3ee8a4a01dea510e035d8b11127bfced753bd1f",
	"gpo_restore":       "182a785ee1505aff96f16916c74714f6f37714c3385f13fe4b6245b344010f3c",
	"gpo_restore_stage": "bd88281dad01544aede8ba51dbdcc69b1345f833f2e8601a66746ed6c94688c7",
	"gpo_status":        "aedeb31b581d956bfd4eebf6bc44acbd5ec3d2633c0ab06e687cb0d70c75df3e",
	"inheritance_block": "ce6436847f4fbe338500c9156b24869662a9ed28dea6ce7d3a29b6dcec337b3f",
	"link_add":          "6521a7aa2540c6136bb1b80e30da4a634f8a0748f9aaf22dff791a5f225356a2",
	"link_enabled":      "ba57edd4acaaadbb99d5955a9f9802368309f3f822f54d76a48fbe24c6ff4da1",
	"link_enforced":     "c2d22fe6134a3d601d2b76e8123648f2472af4c9f8e6ff53d9d99a91af9e8d43",
	"link_order":        "919841951eab1b6758c1ec3268a0462b5c3889664effd11f9d0f75e3141b6e9f",
	"link_remove":       "f8027ec8335eea6c4b239e43d7314b517183a4db54d80debaf9fcbee59cfa3f0",
	"link_tree":         "1e5190f07850800993ea518a19f3b3ddc912e3cf00bda92e455acac496448f39",
	"modeling":          "2bc3d7ec932b480b22c21b82295ead480c8b115497e5d682d790d43405cc47fb",
	"pol_read":          "fc014d39a56a1cd3271ecc9d8485c2d1128eed73c22b829e05e0311feb731432",
	"policy_apply":      "e4064df85b488d6f46892113063afd83890c4bee33725d373f562e9ffcfeabf6",
	"pref_remove":       "d0281a2630a3dc6aead992b93b1759ecb9e4c0cb5896e6bb6e1b6f28afa52312",
	"pref_set":          "0ddce92a06d17fde54d4d360580afc708599ffb6bb7a7131e624b7087d7dfdbf",
	"reg_list":          "c8d36ae7093b04c8911f4618b11fce6424c802fa53479ebd3c7be4409f879ecd",
	"reg_remove":        "fb6c60d988ae5ba8128b8862ebdf99eb7b6fba2ccc9819a13d1c969102c81766",
	"reg_set":           "1237dda157a0744d27e96616f9bf2d8584742780702b86a83d6efde1338ed128",
	"sec_filter_add":    "b9833c1caa9debb5467fcda9ac0f277a5b3a4eefa7550ff4a4a6b8c04d9478af",
	"sec_filter_remove": "2a0e3d704845112251854d20aa8c742f1132710388317a88adf0cf5c75eb520a",
	"status":            "195b0e60188738c1c5ec5111ecc0749581a2f84a871bbe1b38e5f54b361ac17e",
	"wmi_filters":       "72f38ffe7882fd248a8e87215a73b75ea1f92142abed23c4aadf45eaa6715aac",
	"wmi_set":           "3d276d1cb859c48cdf1c4200209f19dc45060b54d441c2b77afd7d851bf56d4e",
}

func pin(name string) string { return pins[name] }
