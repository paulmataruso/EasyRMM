package certauth

// pins are the SHA-256 of each action's assembled script (see Script).
var pins = map[string]string{
	"activity":               "8c875cae020381be4af3c04933cac472786ac7cf8ab5243b9650aa3a3cb0f7a7",
	"ca_certificate":         "5c449613ccdbf234ba5374ae560f6cc2aab760e705a35827b86e694429ae3613",
	"ca_findings":            "fc5a9b0ff70117e67e2d69a57c3f2c7a7967e5f3bc7d642c6c3dfba8b7c91d92",
	"certificate_revoke":     "8e3f3774b0298c0e7e2f473e4204bba26efb5c20210e00ff9c1f73c3d871e01f",
	"certificate_unrevoke":   "d76a9513d0f2337882aa6118f3514c5a46b88438d1d627668badf39f0eeea252",
	"crl_publish":            "f5d0f6f6a3419284d1873cba8111bd8b33437b89e4e82b64a40fa52d6fb9c779",
	"crl_status":             "236579757277ec753934bb26b417fdd05437ff3794f1829b2b7dee69c6ac8f40",
	"request_approve":        "62f1f953a590978b0c51d8d2417ee3f1abb837c3e703dc469a9b220818a9d267",
	"request_deny":           "fa36e3df43472376a9fb82fa2a2be2699061b1e716551e02dd19c52a03d0e366",
	"request_get":            "b8247a303f7da19caef49b8f34e522c5d9250ace8b03693d62079e7c0107551d",
	"requests_list":          "7bfb705cea6e64cd145fd267b3fc2d2c2e397904af7bc03770c19c427a4a0350",
	"requests_pending":       "a46c70712c009acf3a3eb29215be567c96ff5797c280535e046baac6898717bf",
	"revocation_events":      "844b15ca6b4248fdd83a02e5472dde62e162a22b5aafe9a9edba2daa3db336e1",
	"status":                 "a385991aa7bfc6da99bf7762e13e438a1b81e6671cbe39cab1df8d38aed4c124",
	"template_available":     "70d5a7c7e90cb7c86bc5d5ec4107a8003aa2da2c5333c14eb8ba80f5d1a45110",
	"template_list":          "a10a96007d678bc0bc4fdc71b78bae52ec51bfe2aaca111406a911282b95c980",
	"template_publish":       "108cc2d175d509ce756237b989a0c463acac2977767b3d5c0057a312ed729bd6",
	"template_publish_risky": "811ea30a03c303a6c4f4e7506116890beef2c5c312ee41ff2961617f51623254",
	"template_unpublish":     "b518fbf816f5c51bf389f16a83ece322bac4220063a25565eb446a74d9affb46",
}
